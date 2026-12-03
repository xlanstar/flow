@_spi(Benchmark) @testable import FlowLibass
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation
import libass
import Testing

// Reads overlay images on the CPU; allowed in tests only (docs/benchmark.md#zero-copy).

/// Premultiplied BGRA bytes of one pixel.
struct Pixel: Equatable, CustomStringConvertible {
    var blue: UInt8
    var green: UInt8
    var red: UInt8
    var alpha: UInt8

    var description: String { "(r \(red), g \(green), b \(blue), a \(alpha))" }
}

func pixels(of buffer: CVPixelBuffer) -> [[Pixel]] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    return (0..<CVPixelBufferGetHeight(buffer)).map { y in
        (0..<CVPixelBufferGetWidth(buffer)).map { x in
            let bytes = base.load(fromByteOffset: y * rowBytes + x * 4, as: SIMD4<UInt8>.self)
            return Pixel(blue: bytes.x, green: bytes.y, red: bytes.z, alpha: bytes.w)
        }
    }
}

@MainActor
struct ModuleTests {
    @Test func activationRegistersTheRenderer() throws {
        let registrar = RecordingComponentRegistrar()
        try LibassModule().activate(registrar.context)
        let factory = try #require(registrar.subtitleRenderers.first)
        #expect(registrar.subtitleRenderers.count == 1)
        #expect(factory.id == "libass")
        #expect(factory.support(for: .ass))
        #expect(!factory.support(for: .bitmap))
    }
}

// Serialized: libass matches fonts through Core Text, whose fontd round trip never returns once every thread of the
// cooperative pool, where tests run, waits in it. The Subtitle thread is a dedicated thread.
@Suite(.serialized)
struct RendererTests {
    /// Opaque red text, no outline or shadow, bottom center.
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
    Style: Default,Helvetica Neue,32,&H000000FF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

    """
    static let target = OverlayTarget(size: PixelSize(width: 640, height: 360), video: PixelRect(x: 0, y: 0, width: 640, height: 360))

    static func event(_ text: String, at start: Double, for duration: Double?, order: Int = 0, effect: String = "") -> SubtitleEvent {
        .ass(ASSEvent(
            pts: MediaTime(seconds: start),
            duration: duration.map { MediaTime(seconds: $0) },
            line: "\(order),0,Default,,0,0,0,\(effect),\(text)"
        ))
    }

    func makeRenderer(attachments: [FlowModuleAPI.Attachment] = []) throws -> any SubtitleRenderer {
        try LibassRendererFactory().make(assHeader: Self.header, attachments: attachments)
    }

    @Test func drawsOnlyDuringTheEvent() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("Hello", at: 1, for: 1))
        #expect(renderer.render(at: MediaTime(seconds: 0.5), target: Self.target, style: .default) == nil)
        let frame = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default))
        #expect(renderer.render(at: MediaTime(seconds: 2), target: Self.target, style: .default) == nil)

        #expect(CVPixelBufferGetIOSurface(frame.image) != nil)
        #expect(CVPixelBufferGetPixelFormatType(frame.image) == kCVPixelFormatType_32BGRA)
        #expect(CVPixelBufferGetWidth(frame.image) == frame.rect.width)
        #expect(CVPixelBufferGetHeight(frame.image) == frame.rect.height)
        #expect(frame.target == Self.target)
        // A band an eighth of the height high, at the bottom, across the width.
        #expect(frame.rect.x == 0 && frame.rect.width == 640)
        #expect(frame.rect.height % 45 == 0)
        #expect(frame.rect.y >= 180 && frame.rect.y + frame.rect.height <= 360)

        let rows = pixels(of: frame.image)
        let drawn = rows.joined().filter { $0.alpha > 0 }
        #expect(!drawn.isEmpty)
        #expect(drawn.allSatisfy { $0.red <= $0.alpha && $0.green <= $0.alpha && $0.blue <= $0.alpha }, "Premultiplied")
        #expect(drawn.contains(Pixel(blue: 0, green: 0, red: 255, alpha: 255)), "Opaque red inside glyphs")
    }

    @Test func unchangedPictureIsTheSameFrame() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("Hello", at: 1, for: 1))
        let first = try #require(renderer.render(at: MediaTime(seconds: 1.1), target: Self.target, style: .default))
        let second = try #require(renderer.render(at: MediaTime(seconds: 1.5), target: Self.target, style: .default))
        #expect(second.isSame(as: first))

        let larger = OverlayTarget(size: PixelSize(width: 1280, height: 720), video: PixelRect(x: 0, y: 0, width: 1280, height: 720))
        let resized = try #require(renderer.render(at: MediaTime(seconds: 1.5), target: larger, style: .default))
        #expect(!resized.isSame(as: second))
        #expect(resized.target == larger)
        #expect(resized.rect.width == 1280 && resized.rect.height % 90 == 0)
    }

    /// A static line holds until the next event boundary without libass laying it out again.
    @Test func staticEventsReuseUntilTheNextBoundary() throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event("First", at: 1, for: 3, order: 0))
        renderer.add(Self.event("Second", at: 2, for: 1, order: 1))
        let first = try #require(renderer.render(at: MediaTime(seconds: 1.1), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == 2000, "Until the second starts")
        let reused = try #require(renderer.render(at: MediaTime(seconds: 1.9), target: Self.target, style: .default))
        #expect(reused.isSame(as: first))
        #expect(renderer.renderedAt == 1100, "libass not called")

        let both = try #require(renderer.render(at: MediaTime(seconds: 2), target: Self.target, style: .default))
        #expect(!both.isSame(as: first))
        #expect(renderer.renderedAt == 2000 && renderer.reusableUntil == 3000, "Until the second ends")
        let alone = try #require(renderer.render(at: MediaTime(seconds: 3.5), target: Self.target, style: .default))
        #expect(!alone.isSame(as: both))
        #expect(renderer.reusableUntil == 4000)
        #expect(renderer.render(at: MediaTime(seconds: 4), target: Self.target, style: .default) == nil)
        #expect(renderer.reusableUntil == .max, "No later events")
    }

    /// Animated events draw on every call; each frame here differs from the last.
    @Test(arguments: [
        ("{\\fad(1000,0)}Hello", ""),
        ("{\\fade(255,0,255,0,500,500,1000)}Hello", ""),
        ("{\\move(100,250,300,250)}Hello", ""),
        ("{\\t(\\frz90)}Hello", ""),
        ("{\\kf100}Hello", ""),
        ("Hello", "Banner;5"),
        ("Hello", "Scroll up;0;288;5"),
        ("Hello", "Scroll down;0;288;5"),
    ])
    func animatedEventsDrawEveryCall(text: String, effect: String) throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event(text, at: 1, for: 2, effect: effect))
        let first = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == renderer.renderedAt)
        let second = try #require(renderer.render(at: MediaTime(seconds: 1.5), target: Self.target, style: .default))
        #expect(renderer.renderedAt == 1500)
        #expect(!second.isSame(as: first))
    }

    /// One animated event among static ones keeps the picture drawing; once it ends, the rest is reused again.
    @Test func animatedEventStopsReuseWhileShown() throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event("Static", at: 1, for: 3, order: 0))
        renderer.add(Self.event("{\\pos(192,40)\\fad(300,300)}Fading", at: 1, for: 1, order: 1))
        _ = renderer.render(at: MediaTime(seconds: 1.5), target: Self.target, style: .default)
        #expect(renderer.reusableUntil == 1500)
        _ = renderer.render(at: MediaTime(seconds: 2.5), target: Self.target, style: .default)
        #expect(renderer.reusableUntil == 4000)
    }

    @Test(arguments: [
        ("{\\t(\\frz90)}a", "", true),
        ("{\\ t(0,500,\\fs40)}a", "", true),
        ("{\\move(0,0,100,100)}a", "", true),
        ("{\\fad(200,200)}a", "", true),
        ("{\\fade(255,0,255,0,1,2,3)}a", "", true),
        ("{\\k20}a{\\k30}b", "", true),
        ("{\\K20}a", "", true),
        ("{\\kf20}a", "", true),
        ("{\\ko20}a", "", true),
        ("{\\kt20}a", "", true),
        ("a", "Banner;10", true),
        ("a", "Scroll up;0;100;10", true),
        ("a", "Scroll down;0;100;10", true),
        ("a\\Nb\\hc", "", false),
        ("{\\pos(10,10)\\b1\\i1\\fs40\\fnArial\\frz10\\fax0.1\\c&HFF&}a", "", false),
        ("{\\clip(0,0,10,10)\\org(1,1)\\an8\\blur2\\be1}a", "", false),
        ("a", "Karaoke", false),
        ("a", "banner;10", false),
    ])
    func changesWithTime(text: String, effect: String, expected: Bool) {
        let result = text.withCString { text in
            effect.withCString { LibassRenderer.changesWithTime(text: text, effect: $0) }
        }
        #expect(result == expected)
    }

    @Test func goingBackDrawsAgain() throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event("Hello", at: 1, for: 2))
        let first = try #require(renderer.render(at: MediaTime(seconds: 1.5), target: Self.target, style: .default))
        let earlier = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default))
        #expect(renderer.renderedAt == 1200)
        #expect(earlier.isSame(as: first), "libass reports no change")
        #expect(renderer.render(at: MediaTime(seconds: 0.5), target: Self.target, style: .default) == nil)
        #expect(renderer.reusableUntil == 1000)
    }

    /// Adding or flushing events invalidates the reused picture: a late event shows at once.
    @Test func newEventsDrawAgain() throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event("First", at: 1, for: 5, order: 0))
        let first = try #require(renderer.render(at: MediaTime(seconds: 1.1), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == 6000)
        renderer.add(Self.event("{\\pos(192,40)}Late", at: 1, for: 2, order: 1))
        let late = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default))
        #expect(!late.isSame(as: first))
        #expect(renderer.reusableUntil == 3000)

        // Streamed: an open-ended event closes when the next arrives.
        renderer.flush()
        #expect(renderer.render(at: MediaTime(seconds: 7), target: Self.target, style: .default) == nil)
        renderer.add(Self.event("Open", at: 7, for: nil, order: 2))
        _ = try #require(renderer.render(at: MediaTime(seconds: 7.1), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == 7000 + LibassRenderer.openEnded)
        renderer.add(Self.event("Next", at: 8, for: 1, order: 3))
        _ = try #require(renderer.render(at: MediaTime(seconds: 7.2), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == 8000)
    }

    /// The classification follows libass's track: a duplicate it drops does not count, an event from the header does.
    @Test func classifiesTheEventsLibassKeeps() throws {
        let renderer = try LibassRenderer(header: Self.header, attachments: [])
        renderer.add(Self.event("Static", at: 1, for: 4, order: 0))
        renderer.add(Self.event("{\\fad(300,300)}Duplicate", at: 1, for: 4, order: 0))
        _ = try #require(renderer.render(at: MediaTime(seconds: 1.1), target: Self.target, style: .default))
        #expect(renderer.reusableUntil == 5000)

        let header = Self.header + "Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\move(100,250,300,250)}Moving\n"
        let scripted = try LibassRenderer(header: header, attachments: [])
        _ = try #require(scripted.render(at: MediaTime(seconds: 1.5), target: Self.target, style: .default))
        #expect(scripted.reusableUntil == scripted.renderedAt)
        #expect(scripted.render(at: MediaTime(seconds: 3.5), target: Self.target, style: .default) == nil)
        #expect(scripted.reusableUntil == .max)
    }

    @Test func letterboxedTargetKeepsTextOverThePicture() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("Hello", at: 1, for: 1))
        let video = PixelRect(x: 0, y: 60, width: 640, height: 240)
        let frame = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: OverlayTarget(size: Self.target.size, video: video), style: .default))
        let rows = pixels(of: frame.image)
        let drawnRows = rows.indices.filter { y in rows[y].contains { $0.alpha > 0 } }.map { $0 + frame.rect.y }
        #expect(drawnRows.allSatisfy { $0 >= video.y && $0 < video.y + video.height }, "\(drawnRows)")
    }

    /// `sub.scale` enlarges the glyphs; `sub.pos` moves the line up; either draws again.
    @Test func styleScalesAndMovesTheLine() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("Hello", at: 1, for: 1))
        func drawnRows(_ frame: OverlayFrame) -> ClosedRange<Int> {
            let rows = pixels(of: frame.image)
            let drawn = rows.indices.filter { y in rows[y].contains { $0.alpha > 0 } }
            return (drawn.first ?? 0) + frame.rect.y...(drawn.last ?? 0) + frame.rect.y
        }
        let plain = try #require(renderer.render(at: MediaTime(seconds: 1.1), target: Self.target, style: .default))
        let plainRows = drawnRows(plain)

        let scaled = try #require(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: SubtitleStyle(scale: 2, position: 100)))
        #expect(!scaled.isSame(as: plain))
        let scaledRows = drawnRows(scaled)
        #expect(scaledRows.count > plainRows.count * 3 / 2, "\(plainRows) → \(scaledRows)")

        let raised = try #require(renderer.render(at: MediaTime(seconds: 1.3), target: Self.target, style: SubtitleStyle(scale: 1, position: 50)))
        let raisedRows = drawnRows(raised)
        #expect(raisedRows.count == plainRows.count)
        #expect(raisedRows.upperBound < plainRows.lowerBound, "\(plainRows) → \(raisedRows)")
        #expect(raisedRows.lowerBound > 0)
    }

    @Test func flushDropsEvents() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("Hello", at: 1, for: 1))
        #expect(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default) != nil)
        renderer.flush()
        #expect(renderer.render(at: MediaTime(seconds: 1.2), target: Self.target, style: .default) == nil)
    }

    /// An event without a duration lasts until the next one starts.
    @Test func openEndedEventEndsAtTheNext() throws {
        let renderer = try makeRenderer()
        renderer.add(Self.event("First", at: 1, for: nil, order: 0))
        #expect(renderer.render(at: MediaTime(seconds: 5), target: Self.target, style: .default) != nil)
        renderer.add(Self.event("Second", at: 6, for: 0.5, order: 1))
        #expect(renderer.render(at: MediaTime(seconds: 5.9), target: Self.target, style: .default) != nil)
        #expect(renderer.render(at: MediaTime(seconds: 6.6), target: Self.target, style: .default) == nil)
    }

    @Test func millisecondsRoundDown() {
        #expect(LibassRenderer.milliseconds(1_999_999) == 1)
        #expect(LibassRenderer.milliseconds(2_000_000) == 2)
        #expect(LibassRenderer.milliseconds(-1) == -1)
        #expect(LibassRenderer.milliseconds(-1_000_000) == -1)
    }

    @Test func fontsByTypeOrExtension() {
        #expect(FlowModuleAPI.Attachment(name: "a.TTF", mimeType: nil, data: Data()).isFont)
        #expect(FlowModuleAPI.Attachment(name: "a.bin", mimeType: "font/otf", data: Data()).isFont)
        #expect(FlowModuleAPI.Attachment(name: "a.bin", mimeType: "application/x-truetype-font", data: Data()).isFont)
        #expect(!FlowModuleAPI.Attachment(name: "cover.jpg", mimeType: "image/jpeg", data: Data()).isFont)
    }

    @Test func missingHeaderThrows() {
        #expect(throws: LibassError.missingHeader) { try LibassRendererFactory().make(assHeader: nil, attachments: []) }
    }
}

struct CompositorTests {
    static let target = RendererTests.target

    /// Calls `body` with a two-image list: an opaque white 4 × 2 block at (2, 50) and half-covered red over its second
    /// column of the first row.
    func withImages<T>(_ body: (UnsafeMutablePointer<ASS_Image>) -> T) -> T {
        var white = [UInt8](repeating: 255, count: 8)
        var red = [UInt8](repeating: 128, count: 2)
        return white.withUnsafeMutableBufferPointer { whiteBits in
            red.withUnsafeMutableBufferPointer { redBits in
                var second = ASS_Image()
                second.w = 2
                second.h = 1
                second.stride = 2
                second.bitmap = redBits.baseAddress
                second.color = 0xFF00_0000
                second.dst_x = 3
                second.dst_y = 50
                return withUnsafeMutablePointer(to: &second) { secondPointer in
                    var first = ASS_Image()
                    first.w = 4
                    first.h = 2
                    first.stride = 4
                    first.bitmap = whiteBits.baseAddress
                    first.color = 0xFFFF_FF00
                    first.dst_x = 2
                    first.dst_y = 50
                    first.next = secondPointer
                    return withUnsafeMutablePointer(to: &first) { body($0) }
                }
            }
        }
    }

    @Test func bandCoversTheImagesInEighths() {
        let band = withImages { OverlayCompositor.band(of: $0, in: Self.target.size) }
        #expect(band == PixelRect(x: 0, y: 50, width: 640, height: 45))
        let low = withImages { images in
            images.pointee.dst_y = 350
            images.pointee.next?.pointee.dst_y = 350
            return OverlayCompositor.band(of: images, in: Self.target.size)
        }
        #expect(low == PixelRect(x: 0, y: 315, width: 640, height: 45), "Moved up to fit")
    }

    @Test func blendsSourceOverPremultiplied() throws {
        let frame = try #require(withImages { OverlayCompositor().composite($0, target: Self.target) })
        let rows = pixels(of: frame.image)
        let white = Pixel(blue: 255, green: 255, red: 255, alpha: 255)
        #expect(rows[0][2] == white)
        // 50% red over white: red stays, green and blue halve, still opaque.
        #expect(rows[0][3] == Pixel(blue: 127, green: 127, red: 255, alpha: 255))
        #expect(rows[1][3] == white)
        #expect(rows[0][6] == Pixel(blue: 0, green: 0, red: 0, alpha: 0))
        #expect(rows[5][2] == Pixel(blue: 0, green: 0, red: 0, alpha: 0))
    }

    @Test func transparentImagesDrawNothing() {
        let frame = withImages { images in
            images.pointee.color |= 0xFF
            images.pointee.next?.pointee.color |= 0xFF
            return OverlayCompositor().composite(images, target: Self.target)
        }
        #expect(frame == nil)
    }

    @Test(arguments: [(0, 0), (255 * 255, 255), (128 * 255, 128), (100, 0), (128, 1)])
    func div255Rounds(value: UInt32, expected: UInt32) {
        #expect(OverlayCompositor.div255(value) == expected)
    }
}
