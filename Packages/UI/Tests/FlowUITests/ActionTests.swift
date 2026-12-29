@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import SwiftUI
import Testing

/// Key bindings come from the player (`PlayerAPI.bindings`); FlowUI turns them into menu items.
@MainActor
struct ActionTests {
    /// docs/getting-started.md#keyboard-shortcuts.
    @Test(arguments: [
        ("cycle playback.paused", KeyboardShortcut(.space, modifiers: [])),
        ("seek -5", KeyboardShortcut(.leftArrow, modifiers: [])),
        ("seek 5", KeyboardShortcut(.rightArrow, modifiers: [])),
        ("frame-step -1", KeyboardShortcut(",", modifiers: [])),
        ("frame-step", KeyboardShortcut(".", modifiers: [])),
        ("add audio.volume 5", KeyboardShortcut(.upArrow, modifiers: [])),
        ("add audio.volume -5", KeyboardShortcut(.downArrow, modifiers: [])),
        ("cycle audio.mute", KeyboardShortcut("m", modifiers: [])),
        ("cycle window.fullscreen", KeyboardShortcut("f", modifiers: [])),
        ("cycle window.statistics", KeyboardShortcut("i", modifiers: [])),
        ("cycle playback.rate down", KeyboardShortcut("[", modifiers: [])),
        ("cycle playback.rate up", KeyboardShortcut("]", modifiers: [])),
        // mpv's color adjustment keys.
        ("add video.contrast -1", KeyboardShortcut("1", modifiers: [])),
        ("add video.contrast 1", KeyboardShortcut("2", modifiers: [])),
        ("add video.brightness -1", KeyboardShortcut("3", modifiers: [])),
        ("add video.brightness 1", KeyboardShortcut("4", modifiers: [])),
        ("add video.gamma -1", KeyboardShortcut("5", modifiers: [])),
        ("add video.gamma 1", KeyboardShortcut("6", modifiers: [])),
        ("add video.saturation -1", KeyboardShortcut("7", modifiers: [])),
        ("add video.saturation 1", KeyboardShortcut("8", modifiers: [])),
        // mpv's subtitle keys; an uppercase letter is Shift and the letter.
        ("cycle sub.track", KeyboardShortcut("j", modifiers: [])),
        ("cycle sub.track down", KeyboardShortcut("j", modifiers: .shift)),
        ("playlist-prev", KeyboardShortcut(.leftArrow, modifiers: .command)),
        ("playlist-next", KeyboardShortcut(.rightArrow, modifiers: .command)),
    ])
    func defaultShortcuts(command: String, shortcut: KeyboardShortcut) throws {
        let binding = try #require(PlayerController(vocabulary: .flowUI).bindings.first { $0.command.description == command })
        #expect(KeyboardShortcut(binding.key) == shortcut)
    }

    @Test func shortcutsAreUnique() {
        let shortcuts = PlayerController(vocabulary: .flowUI).bindings.map { KeyboardShortcut($0.key) }
        #expect(Set(shortcuts.map { "\($0.key.character) \($0.modifiers.rawValue)" }).count == shortcuts.count)
    }

    @Test func modifiersMapToEventModifiers() throws {
        let chord = try #require(KeyChord(parsing: "Ctrl+Alt+Shift+Meta+DEL"))
        #expect(KeyboardShortcut(chord) == KeyboardShortcut(.deleteForward, modifiers: [.control, .option, .shift, .command]))
    }

    /// The Playback menu keeps its items, order, and dividers; color adjustments go to the Video menu, subtitle tracks and
    /// adjustments to the Subtitles menu, full screen and statistics to the View menu.
    @Test func menuLayout() {
        let bindings = PlayerController(vocabulary: .flowUI).bindings
        let playback = bindings.filter(\.command.isPlaybackCommand)
        let groups = [
            "playback", "seek", "seek", "frame", "frame", "audio", "audio", "audio", "playback", "playback", "playlist", "playlist",
        ]
        #expect(playback.map(\.command.menuGroup) == groups)
        #expect(bindings.filter(\.command.isVideoCommand).map(\.key.description) == ["1", "2", "3", "4", "5", "6", "7", "8", "Meta+k"])
        #expect(bindings.filter(\.command.isSubtitleCommand).map(\.key.key) == ["j", "J", "z", "Z", "F", "G", "r", "R"])
        #expect(bindings.filter(\.command.isWindowCommand).map(\.command.description) == ["cycle window.fullscreen", "cycle window.statistics"])
    }

    /// A `set` binding goes to the menu of its property, as `add` and `cycle` do.
    @Test func setCommandsFollowTheirProperty() throws {
        let fullScreen = try #require(InputCommand(parsing: "set window.fullscreen yes"))
        #expect(fullScreen.isWindowCommand)
        #expect(try #require(InputCommand(parsing: "set sub.track no")).isSubtitleCommand)
        #expect(try #require(InputCommand(parsing: "set audio.volume 50")).menuGroup == "audio")
    }

    @Test func menuTitles() throws {
        let expected: KeyValuePairs<String, (english: String, chinese: String)> = [
            "cycle playback.paused": ("Pause", "暫停"),
            "seek -5": ("Back 5 Seconds", "倒轉 5 秒"),
            "seek 5": ("Forward 5 Seconds", "快轉 5 秒"),
            "seek 2.5": ("Forward 2.5 Seconds", "快轉 2.5 秒"),
            "frame-step -1": ("Previous Frame", "上一幀"),
            "frame-step": ("Next Frame", "下一幀"),
            "playlist-prev": ("Previous File", "上一個檔案"),
            "playlist-next": ("Next File", "下一個檔案"),
            "add audio.volume 5": ("Volume Up", "調高音量"),
            "add audio.volume -5": ("Volume Down", "調低音量"),
            "cycle audio.mute": ("Mute", "靜音"),
            "cycle playback.rate down": ("Slower", "減速"),
            "cycle playback.rate up": ("Faster", "加速"),
            "cycle window.fullscreen": ("Toggle Full Screen", "切換全螢幕"),
            "cycle window.statistics": ("Toggle Statistics", "切換統計資料"),
            "add video.contrast -1": ("Decrease Contrast", "降低對比"),
            "add video.brightness 1": ("Increase Brightness", "提高亮度"),
            "add video.gamma -1": ("Decrease Gamma", "降低 Gamma"),
            "add video.saturation 1": ("Increase Saturation", "提高彩度"),
            "cycle sub.track": ("Next Subtitle Track", "下一個字幕軌"),
            "cycle sub.track down": ("Previous Subtitle Track", "上一個字幕軌"),
            "add sub.delay -0.1": ("Decrease Subtitle Delay", "字幕提早"),
            "add sub.delay 0.1": ("Increase Subtitle Delay", "字幕延後"),
            "add sub.scale 0.1": ("Larger Subtitles", "放大字幕"),
            "add sub.pos -1": ("Move Subtitles Up", "字幕上移"),
            // Command lines are never translated.
            "cycle video.rotate": ("cycle video.rotate", "cycle video.rotate"),
        ]
        for (command, titles) in expected {
            let title = try #require(InputCommand(parsing: command)).title(isPaused: false)
            #expect(Localization.resolve(title, "en_US") == titles.english, "\(command)")
            #expect(Localization.resolve(title, "zh-Hant-TW") == titles.chinese, "\(command)")
        }
    }

    @Test func spaceTogglesPause() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        let space = try #require(InputCommand(parsing: "cycle playback.paused"))
        model.perform(space)
        await settle()
        #expect(model.isPaused)
        #expect(try Localization.resolve(#require(InputCommand(parsing: "cycle playback.paused")).title(isPaused: model.isPaused), "en") == "Play")
        model.perform(space)
        await settle()
        #expect(!model.isPaused)
    }

    @Test func arrowsSeekFiveSecondsExactly() async throws {
        let engine = StubEngine(duration: MediaTime(seconds: 12))
        let model = await engine.loadedModel()
        engine.player.publish(.playbackPosition, MediaTime(seconds: 3))
        for line in ["seek 5", "seek 5", "seek -5"] {
            try model.perform(#require(InputCommand(parsing: line)))
            await settle()
        }
        #expect(engine.seeks.map(\.target) == [.relative(MediaTime(seconds: 5)), .relative(MediaTime(seconds: 5)), .relative(MediaTime(seconds: -5))])
        #expect(engine.targets == [MediaTime(seconds: 8), MediaTime(seconds: 12), MediaTime(seconds: 7)])
        #expect(engine.seeks.allSatisfy { $0.mode == .exact })
    }

    @Test func frameStepKeysStepBothWays() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        for line in ["frame-step -1", "frame-step"] {
            try model.perform(#require(InputCommand(parsing: line)))
            await settle()
        }
        #expect(engine.frameSteps == [.backward, .forward])
        #expect(engine.player.value(of: .playbackPaused))
    }

    @Test func volumeKeysStepAndClamp() async throws {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        try engine.player.set(.audioVolume, to: 97)
        model.perform(InputCommand("add", ["audio.volume", "5"]))
        await settle()
        #expect(engine.player.value(of: .audioVolume) == 100)
        model.perform(InputCommand("add", ["audio.volume", "-5"]))
        model.perform(InputCommand("add", ["audio.volume", "-5"]))
        await settle()
        #expect(engine.player.value(of: .audioVolume) == 90)
        model.perform(InputCommand("cycle", ["audio.mute"]))
        await settle()
        #expect(engine.player.value(of: .audioMute))
    }

    @Test func bracketsStepThroughSpeedPresets() async {
        let engine = StubEngine()
        let model = await engine.loadedModel()
        #expect(model.ratePresets == [0.5, 0.75, 1, 1.25, 1.5, 2])
        let faster = InputCommand("cycle", ["playback.rate", "up"])
        model.perform(faster)
        await settle()
        #expect(engine.player.value(of: .playbackRate) == 1.25)
        for _ in 0..<10 {
            model.perform(faster)
        }
        await settle()
        #expect(engine.player.value(of: .playbackRate) == 2)
        model.perform(InputCommand("cycle", ["playback.rate", "down"]))
        await settle()
        #expect(engine.player.value(of: .playbackRate) == 1.5)
    }

    @Test func fullScreenWorksWithoutMedia() async {
        let engine = StubEngine()
        let model = PlayerModel(player: engine.player)
        let fullScreen = InputCommand("cycle", ["window.fullscreen"])
        #expect(model.canPerform(fullScreen))
        model.perform(fullScreen)
        await settle()
        #expect(engine.player.value(of: .windowFullScreen))
        model.toggleFullScreen()
        await settle()
        #expect(!engine.player.value(of: .windowFullScreen))
    }

    @Test func statisticsToggleWithoutMedia() async {
        let engine = StubEngine()
        let model = PlayerModel(player: engine.player)
        let statistics = InputCommand("cycle", ["window.statistics"])
        #expect(model.canPerform(statistics))
        model.perform(statistics)
        await settle()
        #expect(model.showsStatistics)
        model.showsStatistics = false
        #expect(!engine.player.value(of: .windowStatistics))
    }

    @Test func playbackBindingsNeedMedia() async {
        let engine = StubEngine()
        let model = PlayerModel(player: engine.player)
        for binding in engine.player.bindings where !binding.command.isWindowCommand {
            #expect(!model.canPerform(binding.command))
            model.perform(binding.command)
        }
        await settle()
        #expect(engine.player.value(of: .audioVolume) == 100)
        #expect(engine.player.value(of: .playbackRate) == 1)
        #expect(engine.player.value(of: .videoBrightness) == 0)
        #expect(!engine.player.value(of: .audioMute))
        #expect(!engine.player.value(of: .playbackPaused))
        #expect(engine.seeks.isEmpty)
    }
}
