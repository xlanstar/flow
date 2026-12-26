@testable import FlowUI
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

struct StatisticsReportTests {
    static let locale = Locale(identifier: "en_US_POSIX")

    static let components = {
        var components = ActiveComponents()
        (components.mediaSource, components.demuxer) = ("file", "ffmpeg")
        (components.videoDecoder, components.audioDecoder, components.audioOutput) = ("videotoolbox", "ffmpeg-audio", "avaudio")
        (components.presenter, components.displayRuntime) = ("metal-layer", "metal4")
        (components.subtitleDecoder, components.subtitleRenderer) = ("ffmpeg-subtitle", "libass")
        return components
    }()

    static let hdrVideo = PlayerStatistics.Video(
        source: VideoFormat(
            codec: .hevc, profile: 2, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: 10,
            size: PixelSize(width: 3840, height: 2160),
            color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL),
            hdr: HDRMetadata(displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400),
            frameRate: FrameRate(60_000, 1001)
        ),
        pixelFormat: "p010",
        isNativeLayout: false,
        output: PlayerStatistics.Output(
            size: PixelSize(width: 1920, height: 1080),
            pixelFormat: "rgb10a2Unorm",
            color: OutputColor(primaries: .bt2020, transfer: .smpte2084, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())),
            sourceColor: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, chromaLocation: .topLeft)
        )
    )

    static func statistics(
        dropped: UInt64 = 0, hidden: UInt64 = 0, late: UInt64 = 0, gpuFrames: UInt64 = 0, totalGPUTime: UInt64 = 0, lastGPUTime: UInt64 = 0
    ) -> PlayerStatistics {
        PlayerStatistics(
            playback: PlayerStatistics.Playback(
                framesDropped: dropped, framesHidden: hidden, framesLate: late, audioUnderruns: 1, presentationLatency: 16_700_000
            ),
            display: DisplayCounters(
                lastGPUTime: lastGPUTime, totalGPUTime: totalGPUTime, gpuFrames: gpuFrames, decodedSurfaces: 8,
                decodedSurfaceBytes: 25 * 1024 * 1024
            ),
            planPassCount: 1,
            components: components,
            video: hdrVideo
        )
    }

    static func titles(_ report: StatisticsReport) -> [String] {
        report.sections.map(\.title)
    }

    /// A section's rows as "label: value".
    static func rows(_ report: StatisticsReport, _ title: String) -> [String] {
        report.text.components(separatedBy: "\n\n").first { $0.hasPrefix(title + "\n") }?.split(separator: "\n").dropFirst().map(String.init) ?? []
    }

    @Test func listsFormatsAndCountsSinceTheBaseline() {
        let baseline = Self.statistics(dropped: 5, late: 2, gpuFrames: 100, totalGPUTime: 40_000_000)
        let previous = Self.statistics(dropped: 6, late: 2, gpuFrames: 100, totalGPUTime: 40_000_000)
        // Frames consumed while the window was hidden are not dropped.
        let current = Self.statistics(dropped: 8, hidden: 60, late: 3, gpuFrames: 160, totalGPUTime: 70_000_000)
        let report = StatisticsReport(current, baseline: baseline, previous: previous, locale: Self.locale)
        #expect(Self.titles(report) == ["Video", "Color", "Display", "Output", "Audio", "Subtitles", "Input"])
        #expect(Self.rows(report, "Video") == [
            "Codec: hevc",
            "Resolution: 3840×2160",
            "Frame rate: 59.94 fps",
            "Decoder: videotoolbox",
            "Source format: 4:2:0 · 10-bit",
            "Decoder output: p010 · converted by the decoder",
        ])
        #expect(Self.rows(report, "Color") == [
            "Primaries: bt2020",
            "Transfer: smpte2084 (PQ)",
            "Matrix: bt2020NCL",
            "Range: limited",
            "Mastering luminance: 0.005–1000 cd/m²",
            "MaxCLL: 1000 cd/m²",
            "MaxFALL: 400 cd/m²",
        ])
        #expect(Self.rows(report, "Display") == [
            "Presenter: metal-layer",
            "Runtime: metal4",
            "Render passes: 1",
            "GPU time per frame: 0.50 ms",
            "Decoded surfaces: 8 · 25 MB",
            "Dropped frames: 3",
            "Late frames: 1",
            "Skipped frames: 0",
            "Presentation latency: 16.70 ms",
            "Video sync: audio",
        ])
        #expect(Self.rows(report, "Output") == [
            "Resolution: 1920×1080",
            "Pixel format: rgb10a2Unorm",
            "Primaries: bt2020",
            "Transfer: smpte2084 (PQ)",
            "Dynamic range: EDR",
            "Tone mapping: compositor",
        ])
        #expect(Self.rows(report, "Audio") == ["Decoder: ffmpeg-audio", "Output: avaudio", "Underruns: 0"])
        #expect(Self.rows(report, "Subtitles") == ["Decoder: ffmpeg-subtitle", "Renderer: libass"])
        #expect(Self.rows(report, "Input") == ["Source: file", "Demuxer: ffmpeg"])
    }

    @Test func traditionalChinese() {
        let baseline = Self.statistics(dropped: 5, late: 2, gpuFrames: 100, totalGPUTime: 40_000_000)
        let current = Self.statistics(dropped: 8, late: 3, gpuFrames: 160, totalGPUTime: 70_000_000)
        let report = StatisticsReport(current, baseline: baseline, previous: baseline, locale: Locale(identifier: "zh-Hant-TW"))
        #expect(Self.titles(report) == ["影像", "色彩", "顯示", "輸出", "音訊", "字幕", "輸入"])
        #expect(Self.rows(report, "影像") == [
            "編碼: hevc",
            "解析度: 3840×2160",
            "幀率: 59.94 fps",
            "解碼器: videotoolbox",
            "來源格式: 4:2:0 · 10-bit",
            "解碼輸出: p010 · 由解碼器轉換",
        ])
        #expect(Self.rows(report, "色彩") == [
            "原色: bt2020",
            "轉換函數: smpte2084 (PQ)",
            "矩陣: bt2020NCL",
            "範圍: limited",
            "母帶亮度: 0.005–1000 cd/m²",
            "MaxCLL: 1000 cd/m²",
            "MaxFALL: 400 cd/m²",
        ])
        #expect(Self.rows(report, "顯示") == [
            "呈現器: metal-layer",
            "Runtime: metal4",
            "渲染 pass 數: 1",
            "每幀 GPU 時間: 0.50 ms",
            "解碼 surface: 8 · 25 MB",
            "丟棄幀: 3",
            "延遲幀: 1",
            "略過幀: 0",
            "呈現延遲: 16.70 ms",
            "影像同步: audio",
        ])
        #expect(Self.rows(report, "輸出").last == "色調映射: 系統合成器")
        #expect(Self.rows(report, "音訊") == ["解碼器: ffmpeg-audio", "輸出: avaudio", "緩衝不足: 0"])
        #expect(Self.rows(report, "字幕") == ["解碼器: ffmpeg-subtitle", "渲染器: libass"])
        #expect(Self.rows(report, "輸入") == ["來源: file", "解封裝器: ffmpeg"])
    }

    /// `render.tonemap` that maps HDR in the graph names the curve or node.
    @Test func graphToneMapping() {
        let output = PlayerStatistics.Output(
            size: PixelSize(width: 1920, height: 1080),
            pixelFormat: "rgba16Float",
            color: OutputColor(primaries: .smpte432, transfer: .linear, dynamicRange: .extended),
            sourceColor: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL),
            toneMapper: "bt2390"
        )
        let video = PlayerStatistics.Video(source: Self.hdrVideo.source, pixelFormat: "p010", isNativeLayout: false, output: output)
        let statistics = PlayerStatistics(components: Self.components, video: video)
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Self.locale)
        #expect(Self.rows(report, "Output").map { $0.split(separator: ": ").last.map(String.init) ?? "" } == [
            "1920×1080",
            "rgba16Float",
            "smpte432",
            "linear",
            "EDR",
            "bt2390",
        ])
    }

    /// One row per Frame Graph segment, its time per frame since the last read, then the frames read ahead.
    @Test(arguments: ["en_US_POSIX", "zh-Hant"])
    func frameGraphSegments(locale: String) {
        func statistics(_ frames: UInt64, _ time: UInt64) -> PlayerStatistics {
            var statistics = Self.statistics()
            statistics.frameSegments = [
                PlayerStatistics.FrameSegment(runtime: "vapoursynth", nodes: ["vapoursynth.script"], outputFrames: frames, time: time),
                PlayerStatistics.FrameSegment(runtime: "mock", nodes: ["a", "b"], bypassReason: "no frame within 1 second", outputFrames: 3),
            ]
            statistics.prereadFrames = 4
            return statistics
        }
        let previous = statistics(100, 200_000_000)
        let report = StatisticsReport(statistics(150, 350_000_000), baseline: previous, previous: previous, locale: Locale(identifier: locale))
        let english = locale == "en_US_POSIX"
        #expect(Self.titles(report)[2] == "Frame Graph")
        #expect(Self.rows(report, "Frame Graph") == [
            "vapoursynth: vapoursynth.script · 3.00 ms",
            english ? "mock: a, b · bypassed: no frame within 1 second" : "mock: a, b · 已旁通：no frame within 1 second",
            english ? "Read ahead: 4" : "預讀: 4",
        ])
        let started = StatisticsReport(statistics(150, 300_000_000), baseline: Self.statistics(), previous: Self.statistics(), locale: Self.locale)
        #expect(Self.rows(started, "Frame Graph").first == "vapoursynth: vapoursynth.script · 2.00 ms", "Since it started")
    }

    /// A segment that retimes shows its output rate; entries left out show why; Display Graph nodes show their pass, and
    /// entries with no effect, such as one whose hook never fires, why; modules' nodes left out, entries turned off, and
    /// steps a running entry leaves out do not show.
    @Test(arguments: ["en_US_POSIX", "zh-Hant"])
    func retimingSkippedEntriesAndDisplayNodes(locale: String) {
        var statistics = Self.statistics()
        statistics.frameSegments = [
            PlayerStatistics.FrameSegment(runtime: "mock", nodes: ["same"], outputFrames: 2, time: 2_000_000, frameRate: FrameRate(60_000, 1001)),
            PlayerStatistics.FrameSegment(runtime: "vapoursynth", nodes: ["vapoursynth.script"], outputFrames: 2, time: 4_000_000, frameRate: FrameRate(120)),
        ]
        statistics.nodes = [
            PlayerStatistics.NodeStatus(id: "same", position: .frame(entry: 0), segment: 0),
            PlayerStatistics.NodeStatus(id: "vapoursynth.script", position: .frame(entry: 1), segment: 1),
            PlayerStatistics.NodeStatus(id: "vapoursynth.script", position: .frame(entry: 2), skippedReason: "Python exception"),
            PlayerStatistics.NodeStatus(id: "sharpen", position: .display(hook: "main", entry: nil), pass: 1),
            PlayerStatistics.NodeStatus(id: "lanczos", position: .display(hook: "scale", entry: nil), skippedReason: "render.scale is not lanczos"),
            PlayerStatistics.NodeStatus(id: "a.glsl#0@main", position: .display(hook: "linear", entry: 0), skippedReason: "linear is not available"),
            PlayerStatistics.NodeStatus(id: "blur", position: .display(hook: nil, entry: 1), type: "blur", skippedReason: "no node type blur"),
            PlayerStatistics.NodeStatus(id: "off", position: .display(hook: "main", entry: 2), type: "off", skippedReason: "bypassed"),
            PlayerStatistics.NodeStatus(id: "x2", position: .display(hook: "main", entry: 3), type: "up", pass: 2),
            PlayerStatistics.NodeStatus(id: "x4", position: .display(hook: "main", entry: 3), type: "up", skippedReason: "not needed"),
            PlayerStatistics.NodeStatus(id: "edges", position: .display(hook: "main", entry: 4), type: "sharp", pass: 3, savesTexture: true),
            PlayerStatistics.NodeStatus(id: "last", position: .display(hook: "main", entry: 4), type: "sharp", skippedReason: "not needed"),
        ]
        let report = StatisticsReport(statistics, baseline: PlayerStatistics(), previous: PlayerStatistics(), locale: Locale(identifier: locale))
        let english = locale == "en_US_POSIX"
        #expect(Self.titles(report)[2...3] == ["Frame Graph", "Display Graph"])
        #expect(Self.rows(report, "Frame Graph") == [
            "mock: same · 1.00 ms",
            "vapoursynth: vapoursynth.script · 2.00 ms · 120 fps",
            english ? "vapoursynth.script: skipped: Python exception" : "vapoursynth.script: 已略過：Python exception",
            english ? "Read ahead: 0" : "預讀: 0",
        ])
        #expect(Self.rows(report, "Display Graph") == [
            english ? "main: sharpen · pass 2" : "main: sharpen · 第 2 個 pass",
            english ? "linear: a.glsl#0@main · skipped: linear is not available" : "linear: a.glsl#0@main · 已略過：linear is not available",
            english ? "blur: skipped: no node type blur" : "blur: 已略過：no node type blur",
            english ? "main: x2 · pass 3" : "main: x2 · 第 3 個 pass",
            english ? "main: edges · pass 4" : "main: edges · 第 4 個 pass",
            english ? "main: last · skipped: not needed" : "main: last · 已略過：not needed",
        ])
    }

    /// PIPE-09, PIPE-10: a Display Graph node's GPU time is its pass's since the last read, or since the plan was built
    /// when that read had other passes; a sampler's pass runs built-in steps too; a bypassed node shows why.
    @Test(arguments: ["en_US_POSIX", "zh-Hant"])
    func displayNodeTimesAndBypasses(locale: String) {
        func statistics(frames: UInt64, time: UInt64, pass: Int = 1) -> PlayerStatistics {
            var statistics = Self.statistics()
            statistics.nodes = [
                PlayerStatistics.NodeStatus(
                    id: "a.glsl#0@main", position: .display(hook: "main", entry: 0), type: "user-shader.a.glsl", pass: pass, gpuFrames: frames,
                    gpuTime: time
                ),
                PlayerStatistics.NodeStatus(
                    id: "lanczos", position: .display(hook: "scale", entry: nil), pass: 3, gpuFrames: 4, gpuTime: 2_000_000, sharesPass: true
                ),
                PlayerStatistics.NodeStatus(
                    id: "slow.glsl#0@main", position: .display(hook: "main", entry: 1), type: "user-shader.slow.glsl", bypassReason: "took 50.0 ms"
                ),
            ]
            return statistics
        }
        let english = locale == "en_US_POSIX"
        let previous = statistics(frames: 10, time: 10_000_000)
        let report = StatisticsReport(statistics(frames: 20, time: 30_000_000), baseline: previous, previous: previous, locale: Locale(identifier: locale))
        #expect(Self.rows(report, "Display Graph") == [
            english ? "main: a.glsl#0@main · pass 2 · 2.00 ms" : "main: a.glsl#0@main · 第 2 個 pass · 2.00 ms",
            english ? "scale: lanczos · pass 4 with built-in steps · 0.50 ms" : "scale: lanczos · 第 4 個 pass（含內建步驟） · 0.50 ms",
            english ? "main: slow.glsl#0@main · bypassed for now: took 50.0 ms" : "main: slow.glsl#0@main · 暫時旁通：took 50.0 ms",
        ])
        let rebuilt = StatisticsReport(statistics(frames: 20, time: 30_000_000, pass: 2), baseline: previous, previous: previous, locale: Self.locale)
        #expect(Self.rows(rebuilt, "Display Graph").first == "main: a.glsl#0@main · pass 3 · 1.50 ms", "Since the plan was built")
    }

    @Test func gpuTimeFallsBackToTheLatestFrame() {
        let sample = Self.statistics(gpuFrames: 10, totalGPUTime: 5_000_000, lastGPUTime: 420_000)
        let report = StatisticsReport(sample, baseline: sample, previous: sample, locale: Self.locale)
        #expect(Self.rows(report, "Display").contains("GPU time per frame: 0.42 ms"))
    }

    /// A presenter paired again restarts the display counters from 0.
    @Test func displayCountersRestart() {
        #expect(StatisticsReport.delta(3, from: 10) == 3)
        #expect(StatisticsReport.delta(13, from: 10) == 3)
    }

    @Test func audioOnlyHasNoVideoOrDisplay() {
        var components = ActiveComponents()
        (components.mediaSource, components.demuxer, components.audioDecoder) = ("file", "ffmpeg", "ffmpeg-audio")
        var statistics = PlayerStatistics(components: components)
        statistics.playback.audioUnderruns = 2
        let report = StatisticsReport(statistics, baseline: PlayerStatistics(), previous: PlayerStatistics(), locale: Self.locale)
        #expect(Self.titles(report) == ["Audio", "Input"])
        #expect(Self.rows(report, "Audio") == ["Decoder: ffmpeg-audio", "Output: –", "Underruns: 2"])
        #expect(Self.rows(report, "Input") == ["Source: file", "Demuxer: ffmpeg"])
    }

    @Test func nativeLayoutAndUnsignaledColor() {
        let video = PlayerStatistics.Video(
            source: VideoFormat(codec: .h264, chromaFormat: .yuv420, chromaBitDepth: 8, size: PixelSize(width: 1920, height: 1080)),
            pixelFormat: "nv12",
            isNativeLayout: true
        )
        let statistics = PlayerStatistics(components: Self.components, video: video)
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Self.locale)
        #expect(Self.rows(report, "Video").contains("Decoder output: nv12 · native"))
        #expect(
            Self.rows(report, "Color") == ["Primaries: unspecified", "Transfer: unspecified", "Matrix: unspecified", "Range: limited"],
            "As signaled until the plan resolves it"
        )
    }

    @Test func sectionsHoldMatchingLines() {
        let statistics = PlayerStatistics(components: Self.components)
        let section = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Self.locale).sections[0]
        #expect(section.title == "Display")
        #expect(section.labels.hasPrefix("Presenter\nRuntime\n"))
        #expect(section.values.hasPrefix("metal-layer\nmetal4\n"))
        #expect(section.labels.split(separator: "\n").count == section.count)
        #expect(section.values.split(separator: "\n").count == section.count)
    }

    /// Sections keep their order; the tallest column is as short as it can be.
    @Test func columnsBalanceTheSections() {
        let heights = [8, 9, 11, 8, 5, 4, 4]
        #expect(StatisticsReport.split(heights, into: 1) == [0..<7])
        #expect(StatisticsReport.split(heights, into: 2) == [0..<3, 3..<7])
        #expect(StatisticsReport.split(heights, into: 3) == [0..<2, 2..<4, 4..<7])
        #expect(StatisticsReport.split([8, 9], into: 3) == [0..<1, 1..<2])
        let statistics = PlayerStatistics(components: Self.components)
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Self.locale)
        #expect(report.columns(9) == [0..<1, 1..<2, 2..<3, 3..<4])
        #expect(report.text.hasPrefix("Display\nPresenter: metal-layer\nRuntime: metal4\n"))
    }
}

extension StatisticsReportTests {
    @Test func otherSourceWordsInTraditionalChinese() {
        let video = PlayerStatistics.Video(
            source: VideoFormat(
                codec: .hevc, bitDepth: 10, chromaFormat: nil, chromaBitDepth: 8, size: PixelSize(width: 1920, height: 1080),
                hdr: HDRMetadata(displayPrimaries: [[0.68, 0.32], [0.265, 0.69], [0.15, 0.06], [0.3127, 0.329]])
            ),
            pixelFormat: "nv12",
            isNativeLayout: true
        )
        let statistics = PlayerStatistics(components: Self.components, video: video)
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Locale(identifier: "zh-Hant"))
        #expect(Self.rows(report, "影像").contains("來源格式: 未知色度 · 10-bit（色度 8-bit）"))
        #expect(Self.rows(report, "影像").contains("解碼輸出: nv12 · 原生排列"))
        #expect(Self.rows(report, "色彩").last == "HDR: 僅有原色")
    }

    /// The OSD's values do not wrap: a reason shows its first line, cut with "…" past `reasonLength`.
    @Test func longReasonsAreCut() {
        let traceback = "a.vpy: Failed to evaluate the script:\nPython exception: name 'core' is not defined"
        #expect(StatisticsReport.brief(traceback) == "a.vpy: Failed to evaluate the script:")
        let fits = String(repeating: "a", count: StatisticsReport.reasonLength)
        #expect(StatisticsReport.brief(fits) == fits)
        let long = String(repeating: "a", count: 40) + " " + String(repeating: "b", count: 20)
        #expect(StatisticsReport.brief(long) == String(repeating: "a", count: 40) + " bbbbbb…")
        #expect(StatisticsReport.brief(long).count == StatisticsReport.reasonLength)

        var statistics = Self.statistics()
        statistics.frameSegments = [PlayerStatistics.FrameSegment(runtime: "vapoursynth", nodes: ["vapoursynth.svp"], bypassReason: traceback)]
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Self.locale)
        #expect(Self.rows(report, "Frame Graph").first == "vapoursynth: vapoursynth.svp · bypassed: a.vpy: Failed to evaluate the script:")
    }

    /// While the display paces the video: the mode by its `video.sync` value, the cadence, and the speed changes.
    @Test(arguments: [
        ("en_US_POSIX", ["Video sync: display-resample", "Vsyncs per frame: 2.5", "Speed correction: video +0.100% · audio -0.005%"]),
        ("zh-Hant", ["影像同步: display-resample", "每幀 vsync 數: 2.5", "速度修正: 影像 +0.100% · 音訊 -0.005%"]),
        ("de", ["Videosynchronisation: display-resample", "VSyncs pro Bild: 2,5", "Geschwindigkeitskorrektur: Video +0,100\u{A0}% · Audio -0,005\u{A0}%"]),
    ])
    func displayResample(locale: String, rows: [String]) {
        var statistics = Self.statistics()
        statistics.sync = PlayerStatistics.Sync(mode: .displayResample, videoSpeed: 1.001, audioSpeed: 0.99995, vsyncsPerFrame: 2.5)
        let report = StatisticsReport(statistics, baseline: statistics, previous: statistics, locale: Locale(identifier: locale))
        #expect(Array(Self.rows(report, report.sections[2].title).suffix(3)) == rows)
    }
}
