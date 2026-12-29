import FlowController
@_spi(Testing) import FlowEngine
import FlowLibass
import FlowMedia
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// mov_text subtitles of `h264-movtext.mp4` through the real FFmpeg demuxer and decoder, drawn by the mock renderer or
/// libass.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SubtitleTests {
    func text(_ entry: RenderLog.Entry, _ harness: Harness) -> String? {
        harness.subtitles.log.text(of: entry.overlay)
    }

    /// Overlays show in each cue of the clips and only around it. They follow display time, so while decoding lags the frame
    /// drawn over may be up to two older (`Harness.play(until:)`), plus the rounding of Matroska's millisecond timestamps.
    func checkOverlays(_ entries: [RenderLog.Entry], sourceLocation: SourceLocation = #_sourceLocation) {
        let cues = [(0.2, 0.6), (0.9, 1.3), (1.5, 1.9)]
        let drawn = entries.filter { $0.overlay != nil }.map(\.pts.seconds)
        let frame = 1.0 / 30
        for (start, end) in cues {
            #expect(drawn.contains { $0 >= start - frame && $0 < end }, "cue at \(start)", sourceLocation: sourceLocation)
        }
        for pts in drawn {
            #expect(
                cues.contains { pts >= $0.0 - 2 * frame - 0.001 && pts < $0.1 + frame },
                "overlay at \(pts)",
                sourceLocation: sourceLocation
            )
        }
    }

    @Test func playsTheDefaultTrack() async throws {
        let harness = Harness(subtitles: true, hostClock: ManualHostClock())
        try await harness.load("h264-movtext.mp4")
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(await harness.play { harness.session.state == .ended })

        #expect(harness.subtitles.log.added.withLock { $0 } == ["First", "Second line", "Third"])
        let shown = harness.rendered.map { text($0, harness) }
        #expect(Set(shown.compactMap(\.self)) == ["First", "Second line", "Third"])
        // Each cue shows only around its time. The overlay follows display time, while a frame may show up to a quarter
        // refresh before its pts (FrameSelector), so either edge can be off by that much.
        let cues = [("First", 0.2, 0.6), ("Second line", 0.9, 1.3), ("Third", 1.5, 1.9)]
        for (entry, text) in zip(harness.rendered, shown) {
            guard let (_, start, end) = cues.first(where: { $0.0 == text }) else { continue }
            #expect(entry.pts.seconds >= start - 0.07 && entry.pts.seconds < end + 0.07, "\(text ?? "") at \(entry.pts.seconds)")
        }
        await harness.session.shutdown()
    }

    /// `playback.tracks` from the container: languages, the title in MP4's `name` box, and the default flags.
    @Test func listsTheTracks() async throws {
        let harness = Harness(subtitles: true)
        try await harness.load("h264-movtext-titled.mp4", paused: true)
        #expect(harness.player.value(of: .playbackTracks) == [
            PlayerTrack(kind: .video, number: 1, codec: .h264, isDefault: true, isSelected: true),
            PlayerTrack(kind: .audio, number: 1, codec: .aac, isDefault: true, isSelected: true),
            PlayerTrack(kind: .subtitle, number: 1, codec: .movText, language: "eng", title: "SDH", isDefault: true, isSelected: true),
            PlayerTrack(kind: .subtitle, number: 2, codec: .movText, language: "ger"),
        ])
        await harness.session.shutdown()
    }

    @Test func seekWhilePausedShowsTheCueAtTheTarget() async throws {
        let harness = Harness(subtitles: true)
        try await harness.load("h264-movtext.mp4", paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let flushes = harness.subtitles.log.flushes.load(ordering: .relaxed)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1), mode: .exact))
        #expect(await harness.wait {
            harness.rendered.last.map { text($0, harness) == "Second line" && $0.pts == MediaTime(seconds: 1) } == true
        })
        #expect(harness.subtitles.log.flushes.load(ordering: .relaxed) > flushes)
        await harness.session.shutdown()
    }

    @Test func switchesToTheSecondTrack() async throws {
        let harness = Harness(subtitles: true)
        try await harness.load("h264-movtext.mp4", paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        try harness.player.set(.subTrack, to: 2)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        #expect(harness.player.value(of: .subTrack) == 2)
        // Paused at the start, the German track's first cue shows without a seek.
        #expect(await harness.wait { harness.rendered.last.map { text($0, harness) } == "Erste" })
        #expect(Set(harness.rendered.map(\.generation)).count == 1)
        await harness.session.shutdown()
    }

    /// libass draws each cue only around its time, into IOSurface-backed overlays the plan composites.
    @Test func libassDrawsTheCues() async throws {
        let harness = Harness(modules: [ModuleEntry(LibassModule.self)], hostClock: ManualHostClock())
        try await harness.load("h264-movtext.mp4")
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(harness.session.activeComponents.subtitleDecoder == "ffmpeg-subtitle")
        #expect(harness.session.activeComponents.subtitleRenderer == "libass")
        #expect(await harness.play { harness.session.state == .ended })

        let plan = harness.runtime.plans.withLock(\.last)
        #expect(plan?.passes.count == 1)
        #expect(plan?.passes.last?.overlay != nil)
        checkOverlays(harness.rendered)
        await harness.session.shutdown()
    }

    /// Matroska: the default ASS track with the attached font, then the SRT and WebVTT tracks.
    @Test func matroskaTextTracks() async throws {
        let harness = Harness(subtitles: true)
        try await harness.load("h264-subtitles.mkv", paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(harness.player.value(of: .playbackTracks).filter { $0.kind == .subtitle }.map(\.codec) == [.ass, .subrip, .webvtt])
        #expect(harness.subtitles.log.attachments.withLock { $0 } == ["NotoSansLycian-Regular.ttf"])

        try harness.player.set(.subTrack, to: 2)
        #expect(await harness.wait { harness.rendered.last.map { text($0, harness) } == "Erste" })
        try harness.player.set(.subTrack, to: 3)
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.wait { harness.rendered.last.map { text($0, harness) } == "Deuxième" })
        await harness.session.shutdown()
    }

    /// A Matroska seek resends no earlier block; the demuxer's preroll brings back the event still showing at the target.
    @Test func matroskaSeekShowsTheEventStartedBeforeTheKeyframe() async throws {
        let harness = Harness(subtitles: true)
        try await harness.load("h264-subtitles.mkv", paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        // ASS "Second line" 0.9-1.3 s; the keyframe before 1.2 s is at 1.0 s.
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 1.2), mode: .exact))
        #expect(await harness.wait {
            harness.rendered.last.map { text($0, harness) == "{\\i1}Second{\\i0} line" && $0.pts == MediaTime(seconds: 1.2) } == true
        })
        // WebVTT "Premier" 0.3-0.8 s; the keyframe before 0.6 s is at 0.5 s.
        try harness.player.set(.subTrack, to: 3)
        #expect(await harness.wait { harness.events.contains(.trackSwitched) })
        try await harness.player.execute(.seek, SeekRequest(to: MediaTime(seconds: 0.6), mode: .exact))
        #expect(await harness.wait { harness.rendered.last.map { text($0, harness) } == "Premier" })
        await harness.session.shutdown()
    }

    /// libass draws the ASS track of a Matroska file, override tags and all, only around each event.
    @Test func libassDrawsMatroskaASS() async throws {
        let harness = Harness(modules: [ModuleEntry(LibassModule.self)], hostClock: ManualHostClock())
        try await harness.load("h264-subtitles.mkv")
        #expect(harness.player.value(of: .subTrack) == 1)
        #expect(harness.session.activeComponents.subtitleRenderer == "libass")
        #expect(await harness.play { harness.session.state == .ended })
        checkOverlays(harness.rendered)
        await harness.session.shutdown()
    }

    /// Without a renderer, the default track stays off.
    @Test func offWithoutRenderer() async throws {
        let harness = Harness()
        try await harness.load("h264-movtext.mp4", paused: true)
        #expect(harness.player.value(of: .subTrack) == nil)
        #expect(harness.session.engineThreadIDs.count == 4)
        await harness.session.shutdown()
    }
}
