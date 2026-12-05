import FlowComponents
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os

/// Factories in the order to try them, and why the others declined.
struct Candidates<Factory> {
    var factories: [Factory]
    /// `"id: reason"` of each factory that declined, in registration order.
    var declined: [String]

    init(_ factories: [Factory], declined: [String] = []) {
        self.factories = factories
        self.declined = declined
    }
}

/// One component's choice and fallback (docs/architecture/engine.md#解碼策略): makes candidates in order until one
/// succeeds, skipping those that failed before, and keeps why each failed. A fallback reuses the selector of the first
/// choice, so its error also lists the failures at load.
struct ComponentSelector: Sendable {
    let kind: ComponentKind
    /// ID of the component made last; `nil` before, or after it failed.
    private(set) var chosen: String?
    /// IDs of the candidates that failed, skipped from then on.
    private var failed: [String] = []
    /// `"id: reason"` of each failure, in order.
    private var reasons: [String] = []

    init(_ kind: ComponentKind) {
        self.kind = kind
    }

    /// The first of `ids` that has not failed: what `select` tries first.
    func preferred(_ ids: [String]) -> String? {
        ids.first { !failed.contains($0) }
    }

    /// The chosen component failed with `reason`: later selections skip it and list `reason`.
    mutating func fail(_ reason: String) {
        guard let chosen else { return }
        failed.append(chosen)
        reasons.append("\(chosen): \(reason)")
        self.chosen = nil
    }

    /// Makes the first of `candidates` that has not failed.
    /// - Throws: `allCandidatesFailed` listing every failure so far, then `candidates.declined`.
    mutating func select<Factory, Component>(
        _ candidates: Candidates<Factory>,
        id: (Factory) -> String,
        make: (Factory) throws -> Component
    ) throws(EngineError) -> Component {
        let factories = candidates.factories
        var made: Component?
        try select(ids: factories.map(id), declined: candidates.declined, make: { made = try make(factories[$0]) })
        // Set by the `make` that succeeded.
        return made.unsafelyUnwrapped
    }

    /// Not generic and without an ID closure, so the optimizer clones the loop for no kind (binary size): `make(index)`
    /// keeps the component of `ids[index]`.
    /// A `Make` signpost interval covers it.
    mutating func select(
        ids: [String],
        declined: [String],
        make: (Int) throws -> Void
    ) throws(EngineError) {
        let kind = kind.rawValue
        let signpost = FlowSignpost.beginControl(FlowSignpost.make, kind)
        defer { FlowSignpost.endControl(FlowSignpost.make, signpost) }
        chosen = nil
        for (index, name) in ids.enumerated() {
            guard !failed.contains(name) else { continue }
            do {
                try make(index)
                chosen = name
                return
            } catch {
                let reason = String(describing: error)
                FlowLog.engine.publish(.default, "\(kind) \(name) failed: \(reason)")
                failed.append(name)
                reasons.append("\(name): \(reason)")
            }
        }
        throw .allCandidatesFailed(kind: self.kind, reasons: reasons + declined)
    }
}

// MARK: Ranking

extension ComponentSelector {
    static func videoDecoders(
        _ factories: [any VideoDecoderFactory],
        for format: VideoFormat,
        accepting: Set<VideoPixelFormat>
    ) -> Candidates<any VideoDecoderFactory> {
        rank(factories, id: \.id) { $0.support(for: format, accepting: accepting) }
    }

    static func audioDecoders(_ factories: [any AudioDecoderFactory], for format: AudioFormat) -> Candidates<any AudioDecoderFactory> {
        rank(factories, id: \.id) { $0.support(for: format) }
    }

    static func subtitleDecoders(
        _ factories: [any SubtitleDecoderFactory],
        for format: SubtitleFormat
    ) -> Candidates<any SubtitleDecoderFactory> {
        rank(factories, id: \.id) { $0.support(for: format) }
    }

    /// Demuxers that accept `source`, highest score first, registration order within a score.
    static func demuxers(_ factories: [any DemuxerFactory], for source: any MediaSource) -> Candidates<any DemuxerFactory> {
        Candidates(
            factories.enumerated()
                .map { (index: $0.offset, factory: $0.element, score: $0.element.probe(source)) }
                .filter { $0.score > .unsupported }
                .sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }
                .map(\.factory)
        )
    }

    /// `.hardware` before `.software`, registration order within a tier.
    private static func rank<Factory>(
        _ factories: [Factory],
        id: (Factory) -> String,
        support: (Factory) -> DecoderSupport
    ) -> Candidates<Factory> {
        var hardware: [Factory] = []
        var software: [Factory] = []
        var declined: [String] = []
        for factory in factories {
            switch support(factory) {
            case .hardware: hardware.append(factory)
            case .software: software.append(factory)
            case .none(let reason): declined.append("\(id(factory)): \(reason)")
            }
        }
        return Candidates(hardware + software, declined: declined)
    }
}

/// The core's `MediaOpener`: first registered factory for the URL scheme that opens and connects it.
struct SchemeMediaOpener: MediaOpener {
    let factories: [any MediaSourceFactory]

    func open(_ url: URL) throws -> any MediaSource {
        try openSource(url, cancellation: nil).source
    }

    /// The connected source and the ID of the factory that opened it. `cancellation` gets each source before it connects,
    /// so a connect stalled on the network returns once cancelled (docs/architecture/engine.md#中斷).
    func openSource(_ url: URL, cancellation: MediaCancellation?) throws(EngineError) -> (source: any MediaSource, id: String) {
        let candidates = Self.candidates(factories, for: url)
        guard !candidates.isEmpty else {
            throw .cannotOpen(url, reasons: ["no media source for \(Self.scheme(of: url)) URLs"], failureReason: nil)
        }
        var selector = ComponentSelector(.mediaSource)
        var failureReason: String?
        do {
            let source = try selector.select(Candidates(candidates), id: \.id) { factory in
                do {
                    let source = try factory.open(url)
                    cancellation?.add(source)
                    try source.connect()
                    return source
                } catch {
                    failureReason = failureReason ?? PlayerError.failureReason(of: error)
                    throw error
                }
            }
            return (source, selector.chosen ?? "")
        } catch {
            guard case .allCandidatesFailed(_, let reasons) = error else { throw error }
            throw .cannotOpen(url, reasons: reasons, failureReason: failureReason)
        }
    }

    /// The factories for `url`'s scheme, in the order `openSource` tries them.
    static func candidates(_ factories: [any MediaSourceFactory], for url: URL) -> [any MediaSourceFactory] {
        let scheme = scheme(of: url)
        return factories.filter { $0.schemes.contains(scheme) }
    }

    private static func scheme(of url: URL) -> String {
        url.scheme?.lowercased() ?? "file"
    }
}
