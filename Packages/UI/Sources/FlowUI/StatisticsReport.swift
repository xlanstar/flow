import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import Foundation

/// Sections of labeled values in the statistics OSD, from reads of `PlayerAPI.statistics`
/// (docs/architecture/player-api.md#statistics).
struct StatisticsReport: Equatable {
    /// A section's labels and values as lines that match: the OSD shows each as one text.
    struct Section: Equatable {
        var title: String
        var labels = ""
        var values = ""
        var count = 0
    }

    var sections: [Section] = []
    /// The whole report as plain text, for VoiceOver.
    var text = ""

    /// Splits the sections into `count` runs, in order, with the tallest as short as it can be.
    func columns(_ count: Int) -> [Range<Int>] {
        // A title and the gap above it count as two rows.
        Self.split(sections.map { $0.count + 2 }, into: count)
    }

    /// Splits `heights[start...]`, in order, into `count` runs with the tallest as short as it can be.
    static func split(_ heights: [Int], from start: Int = 0, into count: Int) -> [Range<Int>] {
        guard count > 1, heights.count - start > 1 else { return [start..<heights.count] }
        var best: [Range<Int>] = []
        var bestHeight = Int.max
        var first = 0
        // Leaves at least one section for each later run.
        for end in start + 1...max(start + 1, heights.count - count + 1) {
            first += heights[end - 1]
            let rest = split(heights, from: end, into: count - 1)
            let tallest = rest.reduce(first) { max($0, heights[$1].reduce(0, +)) }
            if tallest < bestHeight { (best, bestHeight) = ([start..<end] + rest, tallest) }
        }
        return best
    }

    /// - Parameters:
    ///   - baseline: The read when the OSD appeared or the file opened; frame counts start from it.
    ///   - previous: The read before `statistics`; GPU time is the mean over the frames since.
    ///   - locale: Language and number format; `.current` follows the app's language.
    init(_ statistics: PlayerStatistics, baseline: PlayerStatistics, previous: PlayerStatistics, locale: Locale = .current) {
        var report = Builder(locale: locale)
        let components = statistics.components
        if let video = statistics.video {
            report.video(video, decoder: components.videoDecoder)
            report.color(video)
        }
        let skippedFrameNodes = statistics.nodes.filter { node in
            guard case .frame = node.position else { return false }
            return node.segment == nil && node.skippedReason != nil
        }
        if !statistics.frameSegments.isEmpty || !skippedFrameNodes.isEmpty {
            report.frameGraph(statistics, skipped: skippedFrameNodes, previous: previous)
        }
        report.displayNodes(statistics, previous: previous)
        if let presenter = components.presenter {
            report.section("Display")
            report.row("Presenter", presenter)
            report.row("Runtime", components.displayRuntime ?? "–")
            report.frames(statistics, baseline: baseline, previous: previous)
        }
        if let output = statistics.video?.output { report.output(output) }
        if let decoder = components.audioDecoder {
            report.section("Audio")
            report.row("Decoder", decoder)
            report.row("Output", components.audioOutput ?? "–")
            report.row("Underruns", "\(Self.delta(statistics.playback.audioUnderruns, from: baseline.playback.audioUnderruns))")
        }
        if let decoder = components.subtitleDecoder {
            report.section("Subtitles")
            report.row("Decoder", decoder)
            report.row("Renderer", components.subtitleRenderer ?? "–")
        }
        if let demuxer = components.demuxer {
            report.section("Input")
            report.row("Source", components.mediaSource ?? "–")
            report.row("Demuxer", demuxer)
        }
        sections = report.sections
        text = report.text
    }

    /// Characters of a bypass or skip reason the OSD shows, "…" included.
    static let reasonLength = 48

    /// A reason's first line, cut to `reasonLength`: the OSD's values do not wrap, so a long one, such as a script's
    /// traceback, would widen the whole panel. The Processing page and MCP show it whole.
    static func brief(_ reason: String) -> String {
        let line = reason.prefix { !$0.isNewline }
        guard line.count > reasonLength else { return String(line) }
        return line.prefix(reasonLength - 1).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Counters only grow, except display ones, which restart when the presenter is paired again.
    static func delta(_ value: UInt64, from start: UInt64) -> UInt64 {
        value >= start ? value - start : value
    }

    /// Appends rows straight into the section texts: no arrays of rows, which keeps the binary small.
    private struct Builder {
        let locale: Locale
        var sections: [Section] = []
        var text = ""

        func localized(_ key: String.LocalizationValue) -> String {
            String(localized: .flowUI(key, locale: locale))
        }

        mutating func section(_ title: String.LocalizationValue) {
            let title = localized(title)
            sections.append(Section(title: title))
            text += (text.isEmpty ? "" : "\n\n") + title
        }

        mutating func row(_ label: String.LocalizationValue, _ value: String) {
            row(verbatim: localized(label), value)
        }

        mutating func row(verbatim label: String, _ value: String) {
            guard var section = sections.popLast() else { return }
            let separator = section.labels.isEmpty ? "" : "\n"
            section.labels += separator + label
            section.values += separator + value
            section.count += 1
            sections.append(section)
            text += "\n\(label): \(value)"
        }

        mutating func video(_ video: PlayerStatistics.Video, decoder: String?) {
            let source = video.source
            section("Video")
            row("Codec", "\(source.codec)")
            row("Resolution", size(source.size))
            if let frameRate = source.frameRate { row("Frame rate", "\(number(frameRate.perSecond, digits: 0...3)) fps") }
            row("Decoder", decoder ?? "–")
            var depth = "\(source.bitDepth)-bit"
            if let chroma = source.chromaBitDepth, chroma != source.bitDepth { depth = localized("\(source.bitDepth)-bit (chroma \(chroma)-bit)") }
            row("Source format", "\(source.chromaFormat?.description ?? localized("unknown chroma")) · \(depth)")
            row("Decoder output", "\(video.pixelFormat) · \(video.isNativeLayout ? localized("native") : localized("converted by the decoder"))")
        }

        /// As signaled, or as the display plan resolved it once compiled.
        mutating func color(_ video: PlayerStatistics.Video) {
            let color = video.output?.sourceColor ?? video.source.color
            section("Color")
            row("Primaries", color.primaries.rawValue)
            row("Transfer", transfer(color.transfer))
            row("Matrix", color.matrix.rawValue)
            row("Range", color.range.rawValue)
            guard let hdr = video.source.hdr, !hdr.isEmpty else { return }
            if let luminance = hdr.displayLuminance {
                row("Mastering luminance", "\(number(luminance.lowerBound, digits: 0...4))–\(number(luminance.upperBound, digits: 0...0)) cd/m²")
            }
            if hdr.maxCLL > 0 { row(verbatim: "MaxCLL", "\(hdr.maxCLL) cd/m²") }
            if hdr.maxFALL > 0 { row(verbatim: "MaxFALL", "\(hdr.maxFALL) cd/m²") }
            if hdr.displayLuminance == nil, hdr.maxCLL == 0, hdr.maxFALL == 0 { row(verbatim: "HDR", localized("primaries only")) }
        }

        /// One row per segment: its nodes, its time per frame since the last read and its output rate if it retimes, or
        /// why it was bypassed; then the entries left out with why, and the frames read ahead.
        mutating func frameGraph(_ statistics: PlayerStatistics, skipped: [PlayerStatistics.NodeStatus], previous: PlayerStatistics) {
            section("Frame Graph")
            var rate = statistics.video?.source.frameRate
            for (index, segment) in statistics.frameSegments.enumerated() {
                let nodes = segment.nodes.joined(separator: ", ")
                if let reason = segment.bypassReason {
                    row(verbatim: segment.runtime, "\(nodes) · \(localized("bypassed: \(brief(reason))"))")
                    continue
                }
                // Since the last read if it had this segment, else since it started.
                var frames = segment.outputFrames
                var time = segment.time
                if let earlier = previous.frameSegments.indices.contains(index) ? previous.frameSegments[index] : nil,
                   earlier.runtime == segment.runtime, earlier.nodes == segment.nodes, earlier.outputFrames < frames {
                    frames -= earlier.outputFrames
                    time = delta(time, from: earlier.time)
                }
                var value = "\(nodes) · \(frames > 0 ? milliseconds(time / frames) : "–")"
                if let output = segment.frameRate, output != rate { value += " · \(number(output.perSecond, digits: 0...3)) fps" }
                rate = segment.frameRate
                row(verbatim: segment.runtime, value)
            }
            for node in skipped {
                row(verbatim: node.id, localized("skipped: \(brief(node.skippedReason ?? ""))"))
            }
            row("Read ahead", "\(statistics.prereadFrames)")
        }

        /// One row per Display Graph node that runs, by hook: its id, pass, and its pass's GPU time per frame since the
        /// last read; the nodes the player bypassed, and those of an entry with no effect, such as one whose hook the
        /// picture never reaches, with why. Modules' nodes left out, such as scalers not picked, entries turned off, and
        /// steps an entry leaves out while others run are not shown.
        mutating func displayNodes(_ statistics: PlayerStatistics, previous: PlayerStatistics) {
            var started = false
            let running = statistics.runningDisplayEntries
            for node in statistics.nodes {
                guard case .display(let hook, let entry) = node.position,
                      node.pass != nil || node.bypassReason != nil || node.isLeftOut && entry.map(running.contains) == false else {
                    continue
                }
                if !started {
                    section("Display Graph")
                    started = true
                }
                guard let hook else {
                    // An entry left out before it made nodes, as in the Frame Graph.
                    row(verbatim: node.id, localized("skipped: \(brief(node.skippedReason ?? ""))"))
                    continue
                }
                if let pass = node.pass {
                    var value = "\(node.id) · \(node.sharesPass ? localized("pass \(pass + 1) with built-in steps") : localized("pass \(pass + 1)"))"
                    // Since the last read if it had this node in this pass, else since the plan was built.
                    var frames = node.gpuFrames
                    var time = node.gpuTime
                    if let earlier = previous.nodes.first(where: { $0.id == node.id && $0.pass == pass }), earlier.gpuFrames < frames {
                        frames -= earlier.gpuFrames
                        time = delta(time, from: earlier.gpuTime)
                    }
                    if frames > 0 { value += " · \(milliseconds(time / frames))" }
                    row(verbatim: hook, value)
                } else if let reason = node.bypassReason {
                    // Only for its time: it runs again later.
                    row(verbatim: hook, "\(node.id) · \(localized("bypassed for now: \(brief(reason))"))")
                } else {
                    row(verbatim: hook, "\(node.id) · \(localized("skipped: \(brief(node.skippedReason ?? ""))"))")
                }
            }
        }

        mutating func output(_ output: PlayerStatistics.Output) {
            section("Output")
            row("Resolution", size(output.size))
            row("Pixel format", output.pixelFormat)
            row("Primaries", output.color.primaries.rawValue)
            row("Transfer", transfer(output.color.transfer))
            row("Dynamic range", output.color.dynamicRange == .extended ? "EDR" : "SDR")
            if case .compositor = output.color.toneMapping {
                row("Tone mapping", localized("compositor"))
            } else if let toneMapper = output.toneMapper {
                row("Tone mapping", toneMapper)
            }
        }

        mutating func frames(_ statistics: PlayerStatistics, baseline: PlayerStatistics, previous: PlayerStatistics) {
            let playback = statistics.playback
            let start = baseline.playback
            if let display = statistics.display {
                // Mean over the frames since the last read; the latest frame alone when none completed.
                let frames = delta(display.gpuFrames, from: previous.display?.gpuFrames ?? 0)
                let time = delta(display.totalGPUTime, from: previous.display?.totalGPUTime ?? 0)
                row("Render passes", "\(statistics.planPassCount)")
                row("GPU time per frame", milliseconds(frames > 0 ? time / frames : display.lastGPUTime))
                row("Decoded surfaces", "\(display.decodedSurfaces) · \(number(Double(display.decodedSurfaceBytes) / 1_048_576, digits: 0...0)) MB")
            }
            let dropped = delta(playback.framesDropped + playback.framesOverflowed, from: start.framesDropped + start.framesOverflowed)
            row("Dropped frames", "\(dropped)")
            row("Late frames", "\(delta(playback.framesLate, from: start.framesLate))")
            if let display = statistics.display {
                row("Skipped frames", "\(delta(display.framesSkipped, from: baseline.display?.framesSkipped ?? 0))")
            }
            row("Presentation latency", milliseconds(UInt64(max(playback.presentationLatency, 0))))
            sync(statistics.sync)
        }

        /// The mode by its `video.sync` value; while the display paces the video, its cadence and the speed changes.
        mutating func sync(_ sync: PlayerStatistics.Sync) {
            row("Video sync", sync.mode.rawValue)
            guard sync.mode == .displayResample, let vsyncs = sync.vsyncsPerFrame else { return }
            row("Vsyncs per frame", number(vsyncs, digits: 0...1))
            row("Speed correction", localized("video \(change(sync.videoSpeed)) · audio \(change(sync.audioSpeed))"))
        }

        /// Names the HDR curves by their common names too.
        private func transfer(_ transfer: TransferCharacteristics) -> String {
            switch transfer {
            case .smpte2084: "\(transfer.rawValue) (PQ)"
            case .aribStdB67: "\(transfer.rawValue) (HLG)"
            default: transfer.rawValue
            }
        }

        private func size(_ size: PixelSize) -> String { "\(size.width)×\(size.height)" }

        private func milliseconds(_ nanoseconds: UInt64) -> String {
            "\(number(Double(nanoseconds) / 1_000_000, digits: 2...2)) ms"
        }

        /// A speed as a signed percent change, e.g. +0.100%.
        private func change(_ speed: Double) -> String {
            (speed - 1).formatted(.percent.precision(.fractionLength(3)).sign(strategy: .always()).locale(locale))
        }

        private func number(_ value: Double, digits: ClosedRange<Int>) -> String {
            value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(locale))
        }

        private func delta(_ value: UInt64, from start: UInt64) -> UInt64 { StatisticsReport.delta(value, from: start) }

        private func brief(_ reason: String) -> String { StatisticsReport.brief(reason) }
    }
}
