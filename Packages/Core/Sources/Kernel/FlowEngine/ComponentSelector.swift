import FlowComponents
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os
import Synchronization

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

/// One component's choice and fallback (docs/architecture/engine.md#decoding): makes candidates in order until one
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

/// The core's `MediaOpener`: first registered factory for the URL scheme that opens and connects it. One per demuxer;
/// `cancel()` interrupts the connects of its opens and cancels the sources it returned that are still alive
/// (docs/architecture/engine.md#interruption).
final class SchemeMediaOpener: MediaOpener {
    /// The sources of `open`, for `cancel()`.
    private struct Opens {
        var isCancelled = false
        /// Connecting, by serial.
        var connecting: [Int: any MediaSource] = [:]
        var serial = 0
        /// Returned, held weakly: a demuxer opens a source per HLS segment and releases it once read.
        var opened: [OpenedSource] = []
    }

    private struct OpenedSource: Sendable {
        weak var source: (any MediaSource & AnyObject)?
    }

    let factories: [any MediaSourceFactory]
    private let opens = Mutex(Opens())

    init(factories: [any MediaSourceFactory]) {
        self.factories = factories
    }

    /// Throws `CancellationError` once cancelled.
    func open(_ url: URL) throws -> any MediaSource {
        let source: any MediaSource
        do {
            source = try openSource(url) { try connectCancellably($0) }.source
        } catch {
            if opens.withLock(\.isCancelled) { throw CancellationError() }
            throw OpenFailure(PlayerError(engine: error))
        }
        let cancelled = opens.withLock { opens in
            guard !opens.isCancelled else { return true }
            opens.opened.removeAll { $0.source == nil }
            // A value source, such as one in memory, never blocks for long.
            if let object = source as? any MediaSource & AnyObject { opens.opened.append(OpenedSource(source: object)) }
            return false
        }
        if cancelled {
            source.cancel()
            throw CancellationError()
        }
        return source
    }

    func cancel() {
        let (connecting, opened) = opens.withLock { opens in
            opens.isCancelled = true
            defer {
                opens.connecting = [:]
                opens.opened = []
            }
            return (Array(opens.connecting.values), opens.opened.compactMap(\.source))
        }
        for source in connecting { source.cancel() }
        for source in opened { source.cancel() }
    }

    /// The connected source and the ID of the factory that opened it. `cancellation` gets each source before it connects,
    /// so a connect stalled on the network returns once cancelled (docs/architecture/engine.md#interruption).
    func openSource(_ url: URL, cancellation: MediaCancellation?) throws(EngineError) -> (source: any MediaSource, id: String) {
        try openSource(url) { source in
            cancellation?.add(source)
            try source.connect()
        }
    }

    private func openSource(
        _ url: URL,
        connect: (any MediaSource) throws -> Void
    ) throws(EngineError) -> (source: any MediaSource, id: String) {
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
                    try connect(source)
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

    /// Connects `source` unless cancelled, so that `cancel()` interrupts the connect.
    private func connectCancellably(_ source: any MediaSource) throws {
        let serial = opens.withLock { opens -> Int? in
            guard !opens.isCancelled else { return nil }
            opens.serial += 1
            opens.connecting[opens.serial] = source
            return opens.serial
        }
        guard let serial else { throw CancellationError() }
        defer { _ = opens.withLock { $0.connecting.removeValue(forKey: serial) } }
        try source.connect()
    }

    /// What `open` throws: the error a demuxer passes on, whose reason in the app's language is the source's
    /// (`PlayerError.failureReason`), e.g. a segment's HTTP status.
    struct OpenFailure: LocalizedError, CustomStringConvertible {
        let description: String
        let errorDescription: String?

        init(_ error: PlayerError) {
            description = error.detail
            errorDescription = error.failureReason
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
