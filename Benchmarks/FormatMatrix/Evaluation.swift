import FlowMedia
import FlowPlayerAPI
import Foundation
import simd

enum Level: String, Encodable, Comparable {
    case pass, warn, fail
    /// Not checked (unsupported or no frame).
    case skip

    private var rank: Int { [.skip: 0, .pass: 1, .warn: 2, .fail: 3][self] ?? 0 }

    static func < (lhs: Level, rhs: Level) -> Bool { lhs.rank < rhs.rank }
}

/// A case's verdict; decides the cell border.
enum Status: String, Encodable, CaseIterable {
    case pass, warn, fail
    /// Unsupported while docs/codecs.md promises it.
    case regression
    /// Unsupported, as documented (or depending on hardware).
    case unsupported
    /// The clip is not what the case describes; Flow is not judged.
    case fixture
    /// Parsed right and drawn by the documented approximation (`Expectation.approximated`); the notes keep its ΔE.
    case approximated
}

struct Check: Encodable {
    var level: Level
    var notes: [String] = []
}

struct RenderMetrics: Encodable {
    /// CIEDE2000 between patch means of Flow and the reference.
    var maxDeltaE: Double
    var meanDeltaE: Double
    var worstPatch: String
    /// Whole frame but the chroma stripes, Display P3 signal, SDR white clipped.
    var psnr: Double
    var frame: Int
}

/// Render thresholds on the worst patch (CIEDE2000): about 1 is a just-noticeable difference; lossy 4:2:0 encodes stay
/// near 1, a wrong matrix, range, or transfer lands far above 8.
enum Thresholds {
    static let pass = 3.0
    static let warn = 8.0
}

struct Evaluation: Encodable {
    var id: String
    var group: Group
    var title: String
    var file: String
    var expectation: Expectation
    var color: String
    var fixtureProblems: [String]
    var supported: Bool
    /// Works although docs/codecs.md says it does not.
    var undocumented: Bool
    var failure: String?
    var parse: Check
    var render: Check
    var metrics: RenderMetrics?
    var status: Status
    /// Decoder, layouts, and output, e.g. `videotoolbox · p010 → rgb10a2Unorm 2020/PQ`.
    var pipeline: String?

    /// Not encoded: big.
    var flow: LightImage?
    var reference: LightImage
    var heat: [Double]?

    private enum CodingKeys: String, CodingKey {
        case id, group, title, file, expectation, color, fixtureProblems, supported, undocumented, failure, parse, render
        case metrics, status, pipeline
    }

    init(_ testCase: Case, fixture: Fixtures.State, capture: Capture.Result?, frame: Int) {
        id = testCase.id
        group = testCase.group
        title = testCase.title
        file = testCase.fileName
        expectation = testCase.expectation
        color = testCase.color.label
        reference = Pattern.reference(testCase, frame: frame)
        switch fixture {
        case .ready: fixtureProblems = []
        case .invalid(_, _, let problems): fixtureProblems = problems
        case .failed(let message): fixtureProblems = [message]
        }
        let video = capture?.video
        supported = video != nil
        undocumented = supported && testCase.expectation == .unsupported
        failure = capture?.failure
        parse = Check(level: .skip)
        render = Check(level: .skip)

        if let video {
            parse = Self.parse(testCase, video: video)
            pipeline = Self.pipeline(video, components: capture?.components)
            if let drawable = capture?.drawable, let output = video.output, capture?.failure == nil {
                let light = drawable.light(output.color)
                flow = light
                let rendered = Self.render(light, reference: reference, frame: frame)
                (render, metrics, heat) = (rendered.check, rendered.metrics, rendered.heat)
            } else {
                render = Check(level: .fail, notes: [capture?.failure ?? "no frame drawn"])
            }
        }

        if !fixtureProblems.isEmpty {
            status = .fixture
        } else if !supported {
            status = testCase.expectation == .supported ? .regression : .unsupported
        } else {
            status = switch max(parse.level, render.level) {
            case .fail: .fail
            case .warn: .warn
            default: .pass
            }
            if testCase.expectation == .approximated, status != .pass, parse.level == .pass, metrics?.frame == frame {
                status = .approximated
            }
        }
    }

    /// Everything that went wrong, for one line.
    var problems: [String] {
        let failures = supported ? [] : [failure ?? ""]
        return (fixtureProblems.map { "fixture: \($0)" } + parse.notes + render.notes + failures).filter { !$0.isEmpty }
    }

    // MARK: Parse

    private static func parse(_ testCase: Case, video: PlayerStatistics.Video) -> Check {
        var notes: [String] = []
        func check(_ field: String, _ actual: some Equatable & CustomStringConvertible, _ expected: some Equatable & CustomStringConvertible) {
            if "\(actual)" != "\(expected)" { notes.append("\(field) \(actual) ≠ \(expected)") }
        }
        let source = video.source
        let color = testCase.color
        let layout = testCase.layout
        check("codec", source.codec.rawValue, testCase.encoder.codec)
        check("size", "\(source.size.width)×\(source.size.height)", "\(testCase.size.width)×\(testCase.size.height)")
        check("depth", source.bitDepth, layout.bitDepth)
        check("chroma", source.chromaFormat.map(\.description) ?? "RGB", layout.chroma.map(\.description) ?? "RGB")
        let signaled = color.signaling != .none
        check("primaries", source.color.primaries.rawValue, signaled ? color.primaries.rawValue : "unspecified")
        check("transfer", source.color.transfer.rawValue, signaled ? color.transfer.rawValue : "unspecified")
        check("matrix", source.color.matrix.rawValue, signaled ? color.matrix.rawValue : "unspecified")
        check("range", source.color.range.rawValue, color.range.rawValue)
        if color.signalsChromaLocation { check("siting", source.color.chromaLocation.rawValue, color.chromaLocation.rawValue) }
        check("HDR10 metadata", source.hdr.map { !$0.isEmpty } ?? false, color.hdr10)
        // What the plan converts from: the truth, with unspecified fields resolved by Flow's defaults.
        // Code points with the same curve or the same chromaticities count as equal here.
        if let resolved = video.output?.sourceColor {
            check("resolved primaries", equivalent(resolved.primaries), equivalent(color.primaries))
            check("resolved transfer", equivalent(resolved.transfer), equivalent(color.transfer))
            check("resolved matrix", resolved.matrix.rawValue, color.matrix.rawValue)
            check("resolved range", resolved.range.rawValue, color.range.rawValue)
            if layout.chroma == .yuv420 { check("resolved siting", resolved.chromaLocation.rawValue, color.chromaLocation.rawValue) }
        } else {
            notes.append("no display plan")
        }
        return Check(level: notes.isEmpty ? .pass : .fail, notes: notes)
    }

    private static func equivalent(_ primaries: ColorPrimaries) -> String {
        primaries == .smpte240m ? ColorPrimaries.smpte170m.rawValue : primaries.rawValue
    }

    private static func equivalent(_ transfer: TransferCharacteristics) -> String {
        [.smpte170m, .bt2020_10, .bt2020_12].contains(transfer) ? TransferCharacteristics.bt709.rawValue : transfer.rawValue
    }

    private static func pipeline(_ video: PlayerStatistics.Video, components: ActiveComponents?) -> String {
        var parts = [components?.videoDecoder ?? "?", video.pixelFormat + (video.isNativeLayout ? "" : " (converted)")]
        if let output = video.output {
            var drawn = "→ \(output.pixelFormat) \(ColorSpec.name(output.color.primaries))/\(ColorSpec.name(output.color.transfer))"
            if case .compositor = output.color.toneMapping { drawn += " tone-mapped" }
            parts.append(drawn)
        }
        if let profile = video.source.profile { parts.append("profile \(profile)") }
        return parts.joined(separator: " · ")
    }

    // MARK: Render

    private struct Rendered {
        var check: Check
        var metrics: RenderMetrics?
        var heat: [Double]?
    }

    private static func render(_ flow: LightImage, reference: LightImage, frame: Int) -> Rendered {
        guard flow.size == reference.size else {
            return Rendered(check: Check(level: .fail, notes: ["drawable \(flow.size) ≠ \(reference.size)"]))
        }
        var worst = (deltaE: 0.0, name: "")
        var sum = 0.0
        for patch in Pattern.patches {
            let deltaE = ColorMath.deltaE2000(ColorMath.lab(flow.mean(of: patch.rect)), ColorMath.lab(reference.mean(of: patch.rect)))
            sum += deltaE
            if deltaE > worst.deltaE { worst = (deltaE, patch.name) }
        }
        var squared = 0.0
        var counted = 0
        var heat = [Double](repeating: 0, count: flow.pixels.count)
        let scale = Pattern.scale(of: flow.size)
        for index in flow.pixels.indices {
            let a = flow.pixels[index], b = reference.pixels[index]
            heat[index] = ColorMath.deltaE76(ColorMath.lab(a), ColorMath.lab(b))
            // The 2-pixel chroma stripes cannot survive subsampling; they are for the eye.
            let (x, y) = (index % flow.size.width / scale, index / flow.size.width / scale)
            if x < 128, y >= 146 { continue }
            let difference = ColorMath.displayP3(a) - ColorMath.displayP3(b)
            squared += (difference * difference).sum() / 3
            counted += 1
        }
        let mse = squared / Double(max(counted, 1))
        let metrics = RenderMetrics(
            maxDeltaE: worst.deltaE,
            meanDeltaE: sum / Double(Pattern.patches.count),
            worstPatch: worst.name,
            psnr: mse > 0 ? 10 * log10(1 / mse) : 99,
            frame: flow.frameNumber
        )
        var check = Check(level: worst.deltaE <= Thresholds.pass ? .pass : worst.deltaE <= Thresholds.warn ? .warn : .fail)
        if check.level != .pass { check.notes.append(String(format: "worst %@ ΔE %.1f", worst.name, worst.deltaE)) }
        if metrics.frame != frame {
            check.level = .fail
            check.notes.append("shows frame \(metrics.frame), not \(frame)")
        }
        return Rendered(check: check, metrics: metrics, heat: heat)
    }
}
