import FlowController
import FlowEngine
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Synchronization
import Testing

/// Matroska, WebM, MPEG-TS, AVI, FLV, and audio files (docs/codecs.md#containers) through the real modules.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ContainerTests {
    /// Frames of each generation in increasing PTS on the 30 fps grid, to Matroska's millisecond timestamps.
    func checkFrames(_ entries: [RenderLog.Entry], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(entries.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed", sourceLocation: sourceLocation)
        for generation in Set(entries.map(\.generation)) {
            let times = entries.filter { $0.generation == generation }.map(\.pts)
            #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, sourceLocation: sourceLocation)
        }
        #expect(entries.allSatisfy { isOnGrid($0.pts) }, sourceLocation: sourceLocation)
        #expect(entries.last.map { abs($0.pts.seconds - 59.0 / 30) < 0.001 } == true, "Ends on the last frame", sourceLocation: sourceLocation)
    }

    func isOnGrid(_ time: MediaTime) -> Bool {
        abs(time.seconds * 30 - (time.seconds * 30).rounded()) < 0.03
    }

    /// Matroska's avcC / hvcC CodecPrivate goes to VideoToolbox as in MP4; an exact seek lands on the target.
    @Test(arguments: [("h264-aac.mkv", VideoPixelFormat.nv12), ("hevc10-aac.mkv", .p010)])
    func matroskaPlaysAndSeeks(_ fixture: String, _ layout: VideoPixelFormat) async throws {
        let harness = Harness()
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(harness.session.activeComponents.audioDecoder == "ffmpeg-audio")
        #expect(await harness.wait { harness.session.state == .playing && harness.position > 0.3 })
        #expect(harness.session.displayPlan?.source.pixelFormat == layout)
        let output = try #require(harness.outputs.last)
        #expect(output.audiblePulls.load(ordering: .relaxed) > 0, "Decoded PCM reaches the output")

        let before = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.waitForRestart(after: before))
        let generation = try #require(harness.rendered.last?.generation)
        #expect(harness.rendered.first { $0.generation == generation }?.pts == MediaTime(seconds: 1.2))
        #expect(await harness.wait { harness.session.state == .ended })
        checkFrames(harness.rendered)
        await harness.session.shutdown()
    }

    /// The avcC / hvcC made from the stream's parameter sets goes to VideoToolbox, the packets as length-prefixed units.
    /// MPEG-TS starts at its earliest packet: AAC priming 1024 samples before the video, which lies off the 30 fps grid.
    /// FLV has no edit list: the video starts at its B-frame delay.
    /// On a virtual clock: in real time, a busy main actor can miss the rest of a 2 s clip.
    @Test(arguments: [
        ("h264-aac.ts", VideoPixelFormat.nv12, 0.021), ("hevc10-hdr10.m2ts", .p010, 0), ("h264-mp3.avi", .nv12, 0),
        ("h264-aac.flv", .nv12, 0.067), ("h264-aac.m2ts", .nv12, 0.021), ("h264-aac-latm.ts", .nv12, 0.021),
    ])
    func annexBPlaysAndSeeks(_ fixture: String, _ layout: VideoPixelFormat, _ start: Double) async throws {
        let harness = Harness(hostClock: ManualHostClock())
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(await harness.play { harness.session.state == .playing && harness.position > 0.3 })
        #expect(harness.session.displayPlan?.source.pixelFormat == layout)
        if fixture != "hevc10-hdr10.m2ts" {
            #expect(try #require(harness.outputs.last).audiblePulls.load(ordering: .relaxed) > 0, "Decoded PCM reaches the output")
        }

        let before = harness.rendered.last?.generation
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.waitForRestart(after: before))
        let generation = try #require(harness.rendered.last?.generation)
        let landing = try #require(harness.rendered.first { $0.generation == generation }?.pts.seconds)
        #expect(landing <= 1.2 && landing > 1.2 - 1.0 / 30, "The frame showing at 1.2 s")
        #expect(await harness.play { harness.session.state == .ended })
        let rendered = harness.rendered
        #expect(rendered.allSatisfy { $0.surfaceID != nil }, "Zero-copy: every frame is IOSurface-backed")
        for generation in Set(rendered.map(\.generation)) {
            let times = rendered.filter { $0.generation == generation }.map(\.pts)
            #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 })
        }
        #expect(rendered.last.map { abs($0.pts.seconds - 59.0 / 30 - start) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }

    /// MPEG-TS whose clock restarts (2.03 s) and wraps (4.66 s) plays on one media time: frames rise across both, audio
    /// goes on, and the duration spans the three segments (docs/architecture/modules.md#ffmpeg). On a virtual clock: in
    /// real time, frames late on a slow machine are skipped, which looks like frames lost.
    @Test func transportStreamPlaysAcrossDiscontinuities() async throws {
        let harness = Harness(hostClock: ManualHostClock())
        try await harness.load("h264-aac-discontinuity.ts")
        #expect(try abs(#require(harness.player.value(of: .playbackDuration)).seconds - 6.138) < 0.001)
        for (target, past) in [(1.6, 2.5), (4.4, 5.0)] {
            let before = harness.rendered.last?.generation
            try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: target), mode: .exact))
            #expect(await harness.waitForRestart(after: before) { harness.position > past })
            let generation = try #require(harness.rendered.last?.generation)
            let landing = try #require(harness.rendered.first { $0.generation == generation }?.pts.seconds)
            #expect(landing <= target && landing > target - 1.0 / 30, "The frame showing at the target")
        }
        #expect(try #require(harness.outputs.last).audiblePulls.load(ordering: .relaxed) > 0)
        #expect(await harness.play { harness.session.state == .ended })
        let rendered = harness.rendered
        for generation in Set(rendered.map(\.generation)) {
            let times = rendered.filter { $0.generation == generation }.map(\.pts)
            #expect(zip(times, times.dropFirst()).allSatisfy { $0 < $1 && ($1 - $0).seconds < 0.1 })
        }
        #expect(rendered.last.map { abs($0.pts.seconds - 6.105) < 0.001 } == true, "Ends on the last frame")
        await harness.session.shutdown()
    }

    /// The projection's roll and DisplayWidth / DisplayHeight reach the plan.
    @Test func matroskaGeometryReachesThePlan() async throws {
        let harness = Harness()
        try await harness.load("h264-rotate90.mkv", paused: true)
        #expect(await harness.wait { harness.rendered.count == 1 })
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 180, height: 320))
        await harness.session.shutdown()
    }

    /// WebM: VP9 from the first keyframe's header, Opus audio.
    @Test(.requiresHardwareVP9)
    func webMPlaysToEnd() async throws {
        let harness = Harness()
        try await harness.load("vp9-opus.webm")
        #expect(harness.session.activeComponents.videoDecoder == "videotoolbox")
        #expect(harness.player.value(of: .videoDisplaySize) == PixelSize(width: 427, height: 180))
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(try #require(harness.outputs.last).audiblePulls.load(ordering: .relaxed) > 0)
        checkFrames(harness.rendered)
        await harness.session.shutdown()
    }

    @Test(arguments: [
        "vorbis-audio-only.ogg", "flac-audio-only.flac", "mp3-audio-only.mp3", "pcm-audio-only.wav", "pcm-bluray-51.m2ts",
        "aac-audio-only.aac", "aac-he-vbr.aac",
    ])
    func audioFilesPlayToEnd(_ fixture: String) async throws {
        let harness = Harness(display: false)
        try await harness.load(fixture)
        #expect(harness.session.activeComponents.videoDecoder == nil)
        #expect(harness.session.activeComponents.audioDecoder == "ffmpeg-audio")
        #expect(await harness.wait { harness.session.state == .ended })
        #expect(harness.position > 1.9)
        await harness.session.shutdown()
    }

    /// Raw ADTS AAC, which libavformat leaves untimed, has a duration and seeks (docs/architecture/modules.md#ffmpeg).
    @Test(arguments: ["aac-audio-only.aac", "aac-he-vbr.aac"])
    func rawADTSHasADurationAndSeeks(_ fixture: String) async throws {
        let harness = Harness(display: false)
        try await harness.load(fixture, paused: true)
        let duration = try #require(harness.player.value(of: .playbackDuration))
        #expect(abs(duration.seconds - 2) < 0.2)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.wait { abs(harness.position - 1) < 0.001 })
        try await harness.player.execute(.play)
        #expect(await harness.wait { harness.position > 1.2 })
        #expect(await harness.wait { harness.session.state == .ended })
        await harness.session.shutdown()
    }
}
