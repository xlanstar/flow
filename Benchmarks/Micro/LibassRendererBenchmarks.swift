import Benchmark
@_spi(Benchmark) import FlowLibass
import FlowMedia
import FlowModuleAPI

func libassRendererBenchmarks() {
    // Subtitle thread, probing frame by frame while a line is shown (for animation): the line has no animation and no
    // event boundary is crossed, so the renderer returns the previous overlay without calling libass.
    Benchmark("LibassRenderer.render.unchanged", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let fixture = try LibassFixture()
        fixture.renderer.add(LibassFixture.event("A subtitle line on the picture", at: 0, for: 1e7))
        guard fixture.render(at: 0) != nil else { return benchmark.error("nothing drawn") }
        benchmark.measure(keeping: fixture) {
            for _ in benchmark.scaledIterations {
                blackHole(fixture.renderNextFrame())
            }
        }
    }

    // The same probe for a line with an animation tag (here a fade-out at its end): libass lays the line out on every
    // call; its picture holds, so nothing is rasterized.
    Benchmark("LibassRenderer.render.animated", configuration: exactAllocationConfiguration(.one, instructionsPercent: 3)) { benchmark in
        let fixture = try LibassFixture()
        fixture.renderer.add(LibassFixture.event("{\\fad(0,200)}A subtitle line on the picture", at: 0, for: 1e7))
        guard fixture.render(at: 0) != nil else { return benchmark.error("nothing drawn") }
        benchmark.measure(keeping: fixture) {
            blackHole(fixture.renderNextFrame())
        }
    }

    // A new line during playback: libass lays it out and rasterizes it, and the renderer composites its images into
    // an overlay image.
    Benchmark("LibassRenderer.render.changed", configuration: exactAllocationConfiguration(.one)) { benchmark in
        let fixture = try LibassFixture()
        let lines = [
            "A subtitle line on the picture",
            "Another line, a little longer than the first",
            "And a third one, which the benchmark measures",
        ]
        for (index, line) in lines.enumerated() {
            fixture.renderer.add(LibassFixture.event(line, at: Double(index), for: 1, order: index))
        }
        // Two lines first, as earlier in playback: the measured one reuses a pooled image and finds fonts loaded.
        for index in 0..<2 {
            guard fixture.render(at: Double(index) + 0.5) != nil else { return benchmark.error("nothing drawn") }
        }
        benchmark.measure(keeping: fixture) {
            blackHole(fixture.render(at: 2.5))
        }
    }
}

/// A libass renderer drawing white outlined text into a 1080p target, its fonts loaded.
private final class LibassFixture {
    /// White text with a black outline, bottom center, as `FFmpegSubtitleDecoder` makes for mov_text.
    static let header = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 384
    PlayResY: 288
    ScaledBorderAndShadow: yes

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, \
    Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, \
    MarginV, Encoding
    Style: Default,Helvetica Neue,16,&Hffffff,&Hffffff,&H0,&H0,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,0

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

    """
    static let target = OverlayTarget(size: PixelSize(width: 1920, height: 1080), video: PixelRect(x: 0, y: 0, width: 1920, height: 1080))

    let renderer: any SubtitleRenderer
    /// Time of `renderNextFrame`, which only moves forward, as during playback.
    private var seconds = 0.0

    init() throws {
        renderer = try LibassRendererFactory().make(assHeader: Self.header, attachments: [])
    }

    /// libass drops an event whose `order` (ReadOrder) it has seen.
    static func event(_ text: String, at start: Double, for duration: Double, order: Int = 0) -> SubtitleEvent {
        .ass(ASSEvent(pts: MediaTime(seconds: start), duration: MediaTime(seconds: duration), line: "\(order),0,Default,,0,0,0,,\(text)"))
    }

    func render(at seconds: Double) -> OverlayFrame? {
        renderer.render(at: MediaTime(seconds: seconds), target: Self.target, style: .default)
    }

    /// The next frame at 24 fps.
    func renderNextFrame() -> OverlayFrame? {
        seconds += 1.0 / 24
        return render(at: seconds)
    }
}
