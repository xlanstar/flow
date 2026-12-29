import FlowMedia
import FlowPlayerAPI

// Defaults, steps, and normalization are the player's policy, so they live with the controller, not in the contract
// (docs/architecture/player-api.md#commands-and-properties).

extension PropertyDescriptor {
    /// Built-in catalog; the controller registers it, so typed keys and names agree on every rule. `render.frame-nodes`
    /// and `render.display-nodes` normalize through `nodeLists`.
    static func builtins(nodeLists: NodeListNormalizer) -> [PropertyDescriptor] {
        playbackAndDisplay + nodeListProperties(nodeLists) + subtitlesAndWindow
    }

    private static let playbackAndDisplay: [PropertyDescriptor] = [
        PropertyDescriptor(
            .playbackState,
            default: .idle,
            readOnly: true,
            summary: "idle, loading, ready, playing, paused, seeking, ended, or error."
        ),
        PropertyDescriptor(
            .playbackPath,
            default: nil,
            readOnly: true,
            summary: "Path of the loaded file (a URL if not a file); null if nothing is loaded."
        ),
        PropertyDescriptor(
            .playbackError,
            default: nil,
            readOnly: true,
            summary: "Why loading or playback failed while playback.state is error; otherwise null."
        ),
        PropertyDescriptor(.playbackPosition, default: .zero, readOnly: true, summary: "Current media time in seconds."),
        PropertyDescriptor(
            .playbackDuration,
            default: nil,
            readOnly: true,
            summary: "Media duration in seconds; null if unknown or nothing is loaded."
        ),
        PropertyDescriptor(
            .playbackSeekable,
            default: false,
            readOnly: true,
            summary: "Whether seek can change the position; false without media, for a live stream, or a server without range requests."
        ),
        PropertyDescriptor(
            .playbackTracks,
            default: [],
            readOnly: true,
            summary: "Tracks of the loaded media: kind, number per kind (sub.track for subtitles), codec, language, title, isDefault, isSelected."
        ),
        PropertyDescriptor(
            .playbackSchemes,
            default: [],
            readOnly: true,
            summary: "URL schemes load opens, e.g. file; they change as modules are enabled or disabled."
        ),
        PropertyDescriptor(.playbackPaused, default: false, summary: "Pause intent; false makes a newly loaded file play."),
        PropertyDescriptor(
            .playbackRate,
            default: 1,
            savable: true,
            steps: [0.5, 0.75, 1, 1.25, 1.5, 2],
            summary: "Speed, 0.25...4 (clamped); audio keeps its pitch."
        ) {
            $0.isFinite ? min(max($0, 0.25), 4) : nil
        },
        PropertyDescriptor(.audioVolume, default: 100, savable: true, summary: "Volume in percent, 0...100 (clamped).") {
            $0.isFinite ? min(max($0, 0), 100) : nil
        },
        PropertyDescriptor(.audioMute, default: false, savable: true, summary: "Mute without changing audio.volume."),
        PropertyDescriptor(
            .audioNormalize,
            default: false,
            savable: true,
            summary: "Bring loudness to -18 LUFS, measured as playback goes (EBU R128); boosts stay below clipping."
        ),
        PropertyDescriptor(
            .audioPassthrough,
            default: false,
            savable: true,
            summary: "Send AC-3, E-AC-3, DTS, and TrueHD undecoded to a receiver when the audio output supports it; at playback.rate 1 only."
        ),
        PropertyDescriptor(
            .videoRotate,
            default: 0,
            savable: true,
            steps: Rotation.allCases.map(\.degrees),
            wrapsSteps: true,
            summary: "Extra clockwise rotation in degrees, a multiple of 90."
        ) {
            Rotation(degrees: $0)?.degrees
        },
        PropertyDescriptor(
            .videoBrightness,
            default: 0,
            savable: true,
            summary: "Brightness offset, -100...100 (clamped); 0 is neutral.",
            normalize: clampAdjustment
        ),
        PropertyDescriptor(
            .videoContrast,
            default: 0,
            savable: true,
            summary: "Contrast gain, -100...100 (clamped); 0 is neutral.",
            normalize: clampAdjustment
        ),
        PropertyDescriptor(
            .videoSaturation,
            default: 0,
            savable: true,
            summary: "Saturation, -100...100 (clamped); 0 is neutral, -100 gray.",
            normalize: clampAdjustment
        ),
        PropertyDescriptor(
            .videoGamma,
            default: 0,
            savable: true,
            summary: "Gamma, -100...100 (clamped); 0 is neutral, higher brightens midtones.",
            normalize: clampAdjustment
        ),
        PropertyDescriptor(
            .videoSync,
            default: .displayResample,
            savable: true,
            summary: "display-resample (default): paced by the display, audio sped up or slowed by at most 1%, when the frame rate fits; audio: by the audio."
        ),
        PropertyDescriptor(
            .videoDisplaySize,
            default: nil,
            readOnly: true,
            summary: "Upright video size in pixels after pixel aspect ratio and rotation, video.rotate included; null without video."
        ),
        PropertyDescriptor(
            .renderScale,
            default: "bilinear",
            savable: true,
            choices: ["bilinear", "auto"],
            choicesFrom: .renderScalers,
            summary: "Scaler: bilinear (default), auto (the first of render.scalers), or an id of render.scalers; bilinear if that is missing."
        ) {
            $0.isEmpty ? nil : $0
        },
        PropertyDescriptor(
            .renderScaleLight,
            default: .auto,
            savable: true,
            summary: "Light a scaler works in: auto (sigmoid up, linear down, gamma for HDR), linear, sigmoid, or gamma."
        ),
        PropertyDescriptor(
            .renderScalers,
            default: [],
            readOnly: true,
            summary: "Ids of the scalers modules offer, in preference order: what render.scale takes besides auto and bilinear."
        ),
        PropertyDescriptor(
            .renderToneMap,
            default: "auto",
            savable: true,
            choices: ["auto", "system", "bt2390"],
            choicesFrom: .renderToneMappers,
            summary: "HDR tone mapping: auto (system where it can), system (the compositor), bt2390, or an id of render.tonemappers; bt2390 if that is missing."
        ) {
            $0.isEmpty ? nil : $0
        },
        PropertyDescriptor(
            .renderToneMappers,
            default: [],
            readOnly: true,
            summary: "Ids of the tone mappers modules offer, in preference order: what render.tonemap takes besides auto, system, and bt2390."
        ),
        PropertyDescriptor(
            .renderDither,
            default: "auto",
            savable: true,
            choices: ["auto", "no", "ordered"],
            choicesFrom: .renderDitherers,
            summary: "Dither: auto (where the drawable has less precision than the picture), no, ordered, or an id of render.ditherers."
        ) {
            $0.isEmpty ? nil : $0
        },
        PropertyDescriptor(
            .renderDitherers,
            default: [],
            readOnly: true,
            summary: "Ids of the dither nodes modules offer, in preference order: what render.dither takes besides auto, no, and ordered."
        ),
    ]

    private static func nodeListProperties(_ normalizer: NodeListNormalizer) -> [PropertyDescriptor] {
        [
            PropertyDescriptor(
                .renderFrameNodes,
                default: [],
                savable: true,
                summary: "Frame Graph nodes in order, objects {type, bypass, ...parameters}: type an id of render.node-types; bad parameters take defaults.",
                normalize: { normalizer.normalize($0)?.nodes },
                invalidParts: { normalizer.normalize($0)?.invalidParts ?? [] }
            ),
            PropertyDescriptor(
                .renderDisplayNodes,
                default: [],
                savable: true,
                summary: "Display Graph nodes, objects {type, bypass, ...parameters} as in render.frame-nodes; in this order within a hook.",
                normalize: { normalizer.normalize($0)?.nodes },
                invalidParts: { normalizer.normalize($0)?.invalidParts ?? [] }
            ),
            PropertyDescriptor(
                .renderNodeTypes,
                default: [],
                readOnly: true,
                summary: "Node types for render.frame-nodes and render.display-nodes: id, title, runtime, graph, and parameters (name, title, kind, default)."
            ),
        ]
    }

    private static let subtitlesAndWindow: [PropertyDescriptor] = [
        PropertyDescriptor(
            .subTrack,
            default: nil,
            selecting: .subtitle,
            summary: "Subtitle track number, 1 for the file's first subtitle track; null is off. Loading picks the default track.",
            normalize: normalizeTrack
        ),
        PropertyDescriptor(
            .subDelay,
            default: 0,
            summary: "Seconds subtitles show later, -3600...3600 (clamped, to the millisecond); negative shows them earlier."
        ) {
            $0.isFinite ? (min(max($0, -3600), 3600) * 1000).rounded() / 1000 : nil
        },
        PropertyDescriptor(.subScale, default: 1, savable: true, summary: "Subtitle font size factor, 0.1...10 (clamped).") {
            $0.isFinite ? (min(max($0, 0.1), 10) * 100).rounded() / 100 : nil
        },
        PropertyDescriptor(
            .subPos,
            default: 100,
            savable: true,
            summary: "Subtitle position, 0 (top of the picture)...100 (as authored, clamped); explicitly positioned lines stay."
        ) {
            min(max($0, 0), 100)
        },
        PropertyDescriptor(
            .windowThumbnails,
            default: true,
            savable: true,
            summary: "Thumbnail of the nearest keyframe while the pointer is over the seek bar."
        ),
    ]

    /// `sub.track`: off, or a track number from 1; the engine turns numbers beyond the file's tracks off.
    private static func normalizeTrack(_ track: Int?) -> Int?? {
        guard let track else { return .some(nil) }
        if track < 1 { return nil }
        return .some(track)
    }

    /// `video.brightness`, `video.contrast`, `video.saturation`, `video.gamma` (mpv's range).
    private static func clampAdjustment(_ value: Int) -> Int? {
        min(max(value, -100), 100)
    }
}
