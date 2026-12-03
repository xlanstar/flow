@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

/// The subtitle track menus: titles from `playback.tracks` and the selection through `sub.track`.
@MainActor
struct SubtitleMenuTests {
    static let english = Locale(identifier: "en_US")

    static func track(_ number: Int, language: String? = nil, title: String? = nil) -> PlayerTrack {
        PlayerTrack(kind: .subtitle, number: number, codec: .movText, language: language, title: title)
    }

    @Test func titlesNameTheLanguageAndTitle() {
        let tracks = [
            Self.track(1, language: "eng", title: "SDH"),
            Self.track(2, language: "ger"),
            Self.track(3, title: "Commentary"),
            Self.track(4),
            Self.track(5, language: "zh-Hant", title: "Chinese, Traditional"),
        ]
        #expect(tracks.map { TrackTitles.title(of: $0, among: tracks, locale: Self.english) } == [
            "English – SDH", "German", "Commentary", "Track 4", "Chinese, Traditional",
        ])
        let chinese = Locale(identifier: "zh-Hant-TW")
        #expect(TrackTitles.title(of: tracks[1], among: tracks, locale: chinese) == "德文")
        #expect(TrackTitles.title(of: tracks[3], among: tracks, locale: chinese) == "第 4 軌")
    }

    @Test func sameNamesGetTheirNumber() {
        let tracks = [Self.track(1, language: "eng"), Self.track(2, language: "eng"), Self.track(3, language: "xx-unknown")]
        #expect(tracks.map { TrackTitles.title(of: $0, among: tracks, locale: Self.english) } == [
            "English (1)", "English (2)", "xx-unknown",
        ])
        #expect(TrackTitles.title(of: tracks[0], among: tracks, locale: Locale(identifier: "zh-Hant")) == "英文（1）")
    }

    /// Subtitles show over video only; choosing a track writes `sub.track`.
    @Test func offeredWithVideoAndSubtitleTracks() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        #expect(!model.offersSubtitles)
        engine.player.publish(.playbackTracks, [
            PlayerTrack(kind: .audio, number: 1, codec: .aac, isSelected: true),
            Self.track(1, language: "eng"),
        ])
        #expect(model.subtitleTracks == [Self.track(1, language: "eng")])
        #expect(!model.offersSubtitles, "No video")
        engine.player.publish(.videoDisplaySize, PixelSize(width: 320, height: 180))
        #expect(model.offersSubtitles)
        model.subtitleTrack = 1
        #expect(engine.player.value(of: .subTrack) == 1)
        model.subtitleTrack = nil
        #expect(engine.player.value(of: .subTrack) == nil)
    }
}
