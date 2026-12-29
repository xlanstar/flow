import Darwin
import FlowDiagnostics
import FlowMedia
public import FlowModuleAPI
import Foundation
import libass
import os

private let log = FlowLog.logger(module: "FlowLibass")

/// ASS events drawn by libass (docs/architecture/subtitles.md#rendering).
@_spi(Benchmark) public struct LibassRendererFactory: SubtitleRendererFactory {
    public var id: String { "libass" }

    public init() {}

    public func support(for kind: SubtitleKind) -> Bool { kind == .ass }

    public func make(assHeader: String?, attachments: [Attachment]) throws -> any SubtitleRenderer {
        try LibassRenderer(header: assHeader, attachments: attachments)
    }
}

enum LibassError: Error, Equatable, CustomStringConvertible {
    case missingHeader
    case initialization(String)

    var description: String {
        switch self {
        case .missingHeader: "missing ASS header"
        case .initialization(let what): "libass initialization failed: \(what)"
        }
    }
}

/// One libass library, renderer, and track. `init` runs on the control plane, everything else on the Subtitle thread.
///
/// Rasterizes only when libass reports a change (`ass_render_frame`'s change flag) or the target or style changed; otherwise
/// returns the previous `OverlayFrame`, so the core skips it. Until the next event boundary, while no shown event changes
/// with time, returns it without calling libass, which would lay the events out again.
final class LibassRenderer: SubtitleRenderer {
    /// Duration of an event that lasts until the next one, until that one arrives.
    static let openEnded: Int64 = 1 << 40

    /// An event as given to libass, kept until it ends so that one lasting until the next event can be closed.
    private struct Chunk {
        var line: String
        var start: Int64
        var duration: Int64
    }

    private let library: OpaquePointer
    private let renderer: OpaquePointer
    private let track: UnsafeMutablePointer<ASS_Track>
    private let compositor = OverlayCompositor()
    private var target: OverlayTarget?
    private var style = SubtitleStyle.default
    private var last: OverlayFrame?
    private var chunks: [Chunk] = []
    private var hasOpenEnded = false
    /// Time of the last `ass_render_frame`; `last` holds from it until `reusableUntil` (ms).
    private(set) var renderedAt: Int64 = 0
    private(set) var reusableUntil = Int64.min
    /// `changesWithTime` of each event in `track`, by index: libass only appends events until a flush.
    private var timed: [Bool] = []

    /// Control plane. Embedded fonts in `attachments` go to libass before its font lookup is set up; the rest of the
    /// fonts come from Core Text.
    init(header: String?, attachments: [Attachment]) throws(LibassError) {
        guard let header else { throw .missingHeader }
        guard let library = ass_library_init() else { throw .initialization("ass_library_init") }
        ass_set_message_cb(library, { level, format, arguments, _ in
            // 0–2 are errors and warnings; the rest is progress chatter.
            guard level <= 2, let format, let arguments else { return }
            var buffer = [UInt8](repeating: 0, count: 512)
            let length = buffer.withUnsafeMutableBytes {
                Int(vsnprintf($0.baseAddress?.assumingMemoryBound(to: CChar.self), $0.count, format, arguments))
            }
            let message = String(decoding: buffer.prefix(min(max(length, 0), buffer.count - 1)), as: UTF8.self)
            log.publish(.default, "libass: \(message)")
        }, nil)
        // Fonts in an [Fonts] section of the script, as well as attachments.
        ass_set_extract_fonts(library, 1)
        for attachment in attachments where attachment.isFont {
            attachment.data.withUnsafeBytes { bytes in
                ass_add_font(library, attachment.name, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count))
            }
        }
        guard let renderer = ass_renderer_init(library) else {
            ass_library_done(library)
            throw .initialization("ass_renderer_init")
        }
        ass_set_fonts(renderer, nil, "Helvetica Neue", Int32(ASS_FONTPROVIDER_CORETEXT.rawValue), nil, 0)
        guard let track = ass_new_track(library) else {
            ass_renderer_done(renderer)
            ass_library_done(library)
            throw .initialization("ass_new_track")
        }
        ass_process_codec_private(track, header, Int32(header.utf8.count))
        self.library = library
        self.renderer = renderer
        self.track = track
        chunks.reserveCapacity(16)
    }

    deinit {
        ass_free_track(track)
        ass_renderer_done(renderer)
        ass_library_done(library)
    }

    func add(_ event: SubtitleEvent) {
        guard case .ass(let event) = event else { return }
        let start = Self.milliseconds(event.pts.nanoseconds)
        let duration = event.duration.map { Self.milliseconds(event.pts.nanoseconds &+ $0.nanoseconds) - start } ?? Self.openEnded
        var closed = false
        if hasOpenEnded {
            // libass events cannot change once drawn, so closing one means giving every kept event again.
            for index in chunks.indices where chunks[index].duration == Self.openEnded && chunks[index].start < start {
                chunks[index].duration = start - chunks[index].start
                closed = true
            }
        }
        let chunk = Chunk(line: event.line, start: start, duration: max(duration, 0))
        chunks.append(chunk)
        hasOpenEnded = chunks.contains { $0.duration == Self.openEnded }
        if closed {
            flushEvents()
            for chunk in chunks { process(chunk) }
        } else {
            process(chunk)
        }
        reusableUntil = .min
    }

    func flush() {
        flushEvents()
        chunks.removeAll(keepingCapacity: true)
        hasOpenEnded = false
        last = nil
        reusableUntil = .min
    }

    func render(at time: MediaTime, target: OverlayTarget, style: SubtitleStyle) -> OverlayFrame? {
        let now = Self.milliseconds(time.nanoseconds)
        let retarget = target != self.target || style != self.style
        // Going back (a `sub.delay` change) draws again rather than trusting the window.
        if !retarget, now >= renderedAt, now < reusableUntil { return last }
        if retarget {
            configure(target)
            apply(style)
        }
        // Ended events are not given again.
        chunks.removeAll { $0.start &+ $0.duration <= now }
        var change: Int32 = 0
        let images = ass_render_frame(renderer, track, now, &change)
        renderedAt = now
        reusableUntil = reuseLimit(after: now)
        guard let images else {
            last = nil
            return nil
        }
        if change == 0, !retarget, let last { return last }
        last = compositor.composite(images, target: target)
        return last
    }

    private func configure(_ target: OverlayTarget) {
        self.target = target
        let size = target.size
        let video = target.video
        ass_set_frame_size(renderer, Int32(size.width), Int32(size.height))
        // Subtitles lay out against the picture; the letterbox stays free (`ass_set_use_margins` off).
        ass_set_margins(
            renderer,
            Int32(video.y),
            Int32(size.height - video.y - video.height),
            Int32(video.x),
            Int32(size.width - video.x - video.width)
        )
    }

    /// mpv `sub-scale` and `sub-pos`: the font scale applies to every event, the line position to events without an
    /// explicit position.
    private func apply(_ style: SubtitleStyle) {
        self.style = style
        ass_set_font_scale(renderer, style.scale)
        ass_set_line_position(renderer, Double(100 - style.position))
    }

    /// The first event start or end after `now`, before which libass draws the same picture; `now` if an event shown at
    /// `now` changes with time. Scans the track once per `ass_render_frame`, which scans it too.
    private func reuseLimit(after now: Int64) -> Int64 {
        let count = Int(track.pointee.n_events)
        guard count > 0, let events = track.pointee.events else { return .max }
        while timed.count < count {
            let event = events[timed.count]
            timed.append(Self.changesWithTime(text: event.Text, effect: event.Effect))
        }
        var limit = Int64.max
        for index in 0..<count {
            let start = events[index].Start
            if start > now {
                limit = min(limit, start)
                continue
            }
            // libass shows an event from its start until before its end.
            let end = start &+ events[index].Duration
            guard now < end else { continue }
            if timed[index] { return now }
            limit = min(limit, end)
        }
        return limit
    }

    /// libass draws the event differently over its time (ass_parse.c, ass_render.c): override tags `\t`, `\move`,
    /// `\fad`, `\fade` and karaoke (`\k`, `\K`, `\kf`, `\ko`, `\kt`), or a Banner or Scroll effect. Tags match
    /// outside override blocks too: a false positive only costs a layout per frame.
    static func changesWithTime(text: UnsafePointer<CChar>?, effect: UnsafePointer<CChar>?) -> Bool {
        if let effect, strncmp(effect, "Banner;", 7) == 0 || strncmp(effect, "Scroll up;", 10) == 0
            || strncmp(effect, "Scroll down;", 12) == 0 {
            return true
        }
        guard var byte = text else { return false }
        while byte.pointee != 0 {
            defer { byte += 1 }
            guard byte.pointee == 0x5C else { continue } // backslash
            // libass skips spaces and tabs between the backslash and the tag name.
            var name = byte + 1
            while name.pointee == 0x20 || name.pointee == 0x09 { name += 1 }
            switch name.pointee {
            case 0x74, 0x6B, 0x4B: // t, k, K
                return true
            case 0x6D where strncmp(name, "move", 4) == 0, 0x66 where strncmp(name, "fad", 3) == 0:
                return true
            default:
                continue
            }
        }
        return false
    }

    private func flushEvents() {
        ass_flush_events(track)
        timed.removeAll(keepingCapacity: true)
    }

    private func process(_ chunk: Chunk) {
        ass_process_chunk(track, chunk.line, Int32(chunk.line.utf8.count), chunk.start, chunk.duration)
    }

    /// libass time: whole milliseconds, rounded down, so event bounds and render times round alike.
    static func milliseconds(_ nanoseconds: Int64) -> Int64 {
        nanoseconds >= 0 ? nanoseconds / 1_000_000 : -((999_999 &- nanoseconds) / 1_000_000)
    }
}

extension Attachment {
    /// A font file, by MIME type or extension (MKV attachments, docs/architecture/subtitles.md#rendering).
    var isFont: Bool {
        let fontTypes: Set = [
            "application/x-truetype-font", "application/x-font-ttf", "application/x-font-otf", "application/x-font",
            "application/vnd.ms-opentype", "application/font-sfnt",
        ]
        if let mimeType = mimeType?.lowercased(), mimeType.hasPrefix("font/") || fontTypes.contains(mimeType) { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["ttf", "otf", "ttc", "otc"].contains(ext)
    }
}
