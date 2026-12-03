@testable import FlowUI
import FlowController
import FlowPlayerAPI
import Foundation
import Testing

/// Tooltips name the keys bound in `PlayerAPI.bindings`, so they follow input.conf.
@MainActor
struct HintTests {
    @Test func defaultBindingsNameTheirKeys() {
        let model = PlayerModel(player: PlayerController(vocabulary: .flowUI))
        #expect(model.hint(.flowUI("Play"), changing: "playback.paused", locale: Locale(identifier: "en")) == "Play (Space)")
        #expect(model.hint(.flowUI("Play"), changing: "playback.paused", locale: Locale(identifier: "zh-Hant-TW")) == "播放（空白鍵）")
        #expect(model.hint(.flowUI("Mute"), changing: "audio.mute", locale: Locale(identifier: "en")) == "Mute (M)")
        #expect(model.hint(.flowUI("Volume"), changing: "audio.volume", locale: Locale(identifier: "en")) == "Volume (↑ ↓)")
        #expect(model.hint(.flowUI("Playback Speed"), changing: "playback.rate", locale: Locale(identifier: "en")) == "Playback Speed ([ ])")
    }

    @Test func userBindingsChangeTheHint() {
        let player = PlayerController(vocabulary: .flowUI)
        let model = PlayerModel(player: player)
        player.replaceUserBindings("m ignore\nCtrl+m cycle audio.mute\nSPACE ignore")
        #expect(model.hint(.flowUI("Mute"), changing: "audio.mute", locale: Locale(identifier: "en")) == "Mute (⌃M)")
        #expect(model.hint(.flowUI("Play"), changing: "playback.paused", locale: Locale(identifier: "en")) == "Play")
    }

    @Test(arguments: [
        ("m", "M"), ("M", "⇧M"), ("Ctrl+Alt+Shift+Meta+x", "⌃⌥⇧⌘X"), ("Meta+o", "⌘O"), ("LEFT", "←"), ("PGDWN", "⇟"),
        ("[", "["), ("Shift+ENTER", "⇧↩"), ("SPACE", "Space"),
    ])
    func keyLabels(text: String, label: String) throws {
        #expect(try #require(KeyChord(parsing: text)).label(locale: Locale(identifier: "en")) == label)
    }
}
