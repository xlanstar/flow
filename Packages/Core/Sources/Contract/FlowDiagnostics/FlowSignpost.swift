public import os

/// Shared signpost logs and interval names, so Instruments shows one lane per pipeline stage (docs/architecture.md#observability).
///
/// Never use on the Audio render thread.
///
/// ```swift
/// FlowSignpost.begin(FlowSignpost.videoDecode)
/// defer { FlowSignpost.end(FlowSignpost.videoDecode) }
/// ```
public enum FlowSignpost {
    /// Data-plane stages; use `begin`, `end`, and `event`.
    public static let pipeline = OSLog(subsystem: FlowLog.subsystem, category: "Pipeline")
    /// Control-plane milestones (load, seek, first frame).
    public static let control = OSSignposter(subsystem: FlowLog.subsystem, category: .pointsOfInterest)

    /// `Demuxer.readPacket`.
    public static let demux: StaticString = "Demux"
    /// `VideoDecoder.decode` / `drain`.
    public static let videoDecode: StaticString = "Decode"
    /// `AudioDecoder.decode` / `drain`.
    public static let audioDecode: StaticString = "AudioDecode"
    /// Frame selection plus `DisplayPipeline.render`.
    public static let render: StaticString = "Render"
    /// Event when the `Presenter` reports a frame on screen.
    public static let present: StaticString = "Present"
    /// Reserved for one interval per GPU pass; no runtime emits it.
    public static let renderPass: StaticString = "RenderPass"
    /// `load` command until playback starts (first frame shown, audio started if playing).
    public static let load: StaticString = "Load"
    /// `seek` command until playback restarts.
    public static let seek: StaticString = "Seek"
    /// `FlowModule.activate`, one interval per module.
    public static let activate: StaticString = "Activate"
    /// Creating one component during a load (source, demuxer, decoder, output, display pipeline).
    public static let make: StaticString = "Make"
    /// `AudioOutput.start`.
    public static let audioStart: StaticString = "AudioStart"
    /// One seek bar thumbnail: keyframe read, decode, and render.
    public static let thumbnail: StaticString = "Thumbnail"
    /// Event when the app is handed files to open (`application(_:open:)`).
    public static let open: StaticString = "Open"
    /// The playback history lookup of a resume point before a load.
    public static let history: StaticString = "History"
    /// Event when the video view enters a window.
    public static let window: StaticString = "Window"

    // Data-plane threads, once per packet or frame: `OSSignposter` allocates three times per interval and once per
    // event; `os_signpost` without a message allocates nothing. Names must be the constants above, which live in this
    // image (`#dsohandle`). Begin and end on the same thread.

    /// Begins a `pipeline` interval.
    public static func begin(_ name: StaticString) {
        os_signpost(.begin, log: pipeline, name: name)
    }

    /// Ends the `pipeline` interval `begin` started.
    public static func end(_ name: StaticString) {
        os_signpost(.end, log: pipeline, name: name)
    }

    /// Begins a `control` interval. Out of line: `OSSignposter` inlines its message packing at every call site.
    @inline(never)
    public static func beginControl(_ name: StaticString, _ detail: String) -> OSSignpostIntervalState {
        control.beginInterval(name, id: control.makeSignpostID(), "\(detail, privacy: .public)")
    }

    /// Begins a `control` interval without a message.
    @inline(never)
    public static func beginControl(_ name: StaticString) -> OSSignpostIntervalState {
        control.beginInterval(name, id: control.makeSignpostID())
    }

    /// Ends the `control` interval `beginControl` started.
    @inline(never)
    public static func endControl(_ name: StaticString, _ state: OSSignpostIntervalState) {
        control.endInterval(name, state)
    }

    /// A `control` event.
    @inline(never)
    public static func eventControl(_ name: StaticString) {
        control.emitEvent(name)
    }

    /// A `pipeline` event.
    public static func event(_ name: StaticString) {
        os_signpost(.event, log: pipeline, name: name)
    }
}
