@testable import FlowController
import FlowMedia
import FlowPlayerAPI
import Observation
import Testing

@MainActor
struct InputTests {
    /// docs/getting-started.md#快捷鍵: the defaults users know.
    @Test func defaultBindings() {
        let bindings = PlayerController().bindings
        #expect(bindings.map { "\($0.key) \($0.command)" } == [
            "SPACE cycle playback.paused",
            "LEFT seek -5",
            "RIGHT seek 5",
            ", frame-step -1",
            ". frame-step",
            "UP add audio.volume 5",
            "DOWN add audio.volume -5",
            "m cycle audio.mute",
            "[ cycle playback.rate down",
            "] cycle playback.rate up",
            "1 add video.contrast -1",
            "2 add video.contrast 1",
            "3 add video.brightness -1",
            "4 add video.brightness 1",
            "5 add video.gamma -1",
            "6 add video.gamma 1",
            "7 add video.saturation -1",
            "8 add video.saturation 1",
            "Meta+k cycle video.rotate",
            "j cycle sub.track",
            "J cycle sub.track down",
            "z add sub.delay -0.1",
            "Z add sub.delay 0.1",
            "F add sub.scale -0.1",
            "G add sub.scale 0.1",
            "r add sub.pos -1",
            "R add sub.pos 1",
        ])
    }

    @Test func vocabularyBindingsFollowTheDefaults() throws {
        let vocabulary = FrontendVocabulary(bindings: [
            InputBinding(KeyChord("f"), InputCommand("cycle", ["window.fullscreen"])),
            InputBinding(KeyChord("m"), InputCommand("cycle", ["window.statistics"])),
        ])
        let player = PlayerController(vocabulary: vocabulary)
        let defaults = PlayerController().bindings
        #expect(player.bindings.count == defaults.count + 1)
        #expect(player.bindings.last?.command.description == "cycle window.fullscreen")
        let mute = try #require(defaults.firstIndex { $0.key == KeyChord("m") })
        #expect(player.bindings[mute].command.description == "cycle window.statistics", "Same key replaces in place")
        player.replaceUserBindings("f ignore")
        #expect(!player.bindings.contains { $0.key == KeyChord("f") })
        player.replaceUserBindings("")
        #expect(player.bindings == PlayerController(vocabulary: vocabulary).bindings)
    }

    @Test(arguments: [
        ("SPACE", KeyChord("SPACE")),
        ("space", KeyChord("SPACE")),
        ("m", KeyChord("m")),
        ("M", KeyChord("M")),
        ("Ctrl+Shift+LEFT", KeyChord("LEFT", control: true, shift: true)),
        ("meta+o", KeyChord("o", meta: true)),
        ("+", KeyChord("+")),
        ("Alt++", KeyChord("+", alt: true)),
        ("PGDWN", KeyChord("PGDWN")),
    ])
    func keyChordsParse(text: String, expected: KeyChord) {
        #expect(KeyChord(parsing: text) == expected)
    }

    @Test(arguments: [
        KeyChord("SPACE"), KeyChord("M"), KeyChord("+", alt: true), KeyChord("LEFT", control: true, alt: true, shift: true, meta: true),
    ])
    func keyChordsWriteAsInputConf(chord: KeyChord) {
        #expect(KeyChord(parsing: chord.description) == chord)
    }

    @Test(arguments: ["", "Ctrl+", "Hyper+a", "Ctrl++a", "NOSUCHKEY", "ab", " "])
    func invalidKeyChords(text: String) {
        #expect(KeyChord(parsing: text) == nil)
    }

    @Test func userBindingsReplaceAddAndIgnoreDefaults() {
        let player = PlayerController()
        let flag = Flag()
        withObservationTracking { _ = player.bindings } onChange: { flag.set() }
        let invalid = player.replaceUserBindings("""
        RIGHT seek 10      # replaces in place
        m ignore           # unbinds
        Meta+r cycle video.rotate
        nonsense
        """)
        #expect(invalid == [4])
        #expect(flag.isSet)
        #expect(player.bindings.map(\.command.description) == [
            "cycle playback.paused", "seek -5", "seek 10", "frame-step -1", "frame-step", "add audio.volume 5", "add audio.volume -5",
            "cycle playback.rate down", "cycle playback.rate up", "add video.contrast -1", "add video.contrast 1",
            "add video.brightness -1", "add video.brightness 1", "add video.gamma -1", "add video.gamma 1",
            "add video.saturation -1", "add video.saturation 1", "cycle video.rotate", "cycle sub.track", "cycle sub.track down",
            "add sub.delay -0.1", "add sub.delay 0.1", "add sub.scale -0.1", "add sub.scale 0.1", "add sub.pos -1", "add sub.pos 1",
            "cycle video.rotate",
        ])
        #expect(player.bindings.last?.key == KeyChord("r", meta: true))
        player.replaceUserBindings("")
        #expect(player.bindings == PlayerController().bindings)
    }

    @Test func confSkipsCommentsAndLaterLinesReplaceEarlier() {
        let text = """
        # comment

        m cycle audio.mute   # trailing comment
        BADKEY cycle audio.mute
        m add audio.volume 10
        f
        f cycle window.fullscreen
        """
        let parsed = InputBinding.list(parsing: text)
        #expect(parsed.bindings == [
            InputBinding(KeyChord("m"), InputCommand("add", ["audio.volume", "10"])),
            InputBinding(KeyChord("f"), InputCommand("cycle", ["window.fullscreen"])),
        ])
        #expect(parsed.invalidLines == [4, 6])
    }

    /// Where each line's key and command are, for editing it in place.
    @Test func documentLocatesKeysAndCommands() {
        let text = "# top\r\n  RIGHT   seek 10   # ten\nnonsense\n\nm ignore"
        let document = InputConfDocument(parsing: text)
        #expect(document.lines.map { String(text[$0.range]) } == ["# top\r\n", "  RIGHT   seek 10   # ten\n", "nonsense\n", "\n", "m ignore"])
        #expect(document.lines.map { $0.key.map { String(text[$0]) } } == [nil, "RIGHT", "nonsense", nil, "m"])
        #expect(document.lines.map { $0.command.map { String(text[$0]) } } == [nil, "seek 10", nil, nil, "ignore"])
        #expect(document.lines[1].binding == InputBinding(KeyChord("RIGHT"), InputCommand("seek", ["10"])))
        #expect(document.invalidLines == [3])
    }

    @Test func defaultBindingsLeaveOutInputConf() {
        let player = PlayerController()
        let defaults = player.bindings
        let flag = Flag()
        withObservationTracking { _ = player.defaultBindings } onChange: { flag.set() }
        player.replaceUserBindings("m ignore")
        #expect(player.defaultBindings == defaults)
        #expect(!flag.isSet)
        let registrar = player.makeRegistrar(owner: "module")
        try? registrar.bind(InputBinding(KeyChord("x"), InputCommand("stop")))
        #expect(flag.isSet)
        #expect(player.defaultBindings == defaults + [InputBinding(KeyChord("x"), InputCommand("stop"))])
    }

    @Test(arguments: [
        ("seek 5", SeekRequest(by: MediaTime(seconds: 5))),
        ("seek -2.5 keyframe", SeekRequest(by: MediaTime(seconds: -2.5), mode: .keyframe)),
        ("seek 30 absolute", SeekRequest(to: MediaTime(seconds: 30))),
        ("seek 30 exact absolute", SeekRequest(to: MediaTime(seconds: 30))),
    ])
    func seekArguments(line: String, expected: SeekRequest) throws {
        let command = try #require(InputCommand(parsing: line))
        #expect(command.arguments(of: .seek) == expected)
    }

    @Test(arguments: [
        ("frame-step", FrameStepRequest.forward), ("frame-step 1", .forward), ("frame-step +1", .forward), ("frame-step -1", .backward),
    ])
    func frameStepArguments(line: String, expected: FrameStepRequest) throws {
        let command = try #require(InputCommand(parsing: line))
        #expect(command.arguments(of: .frameStep) == expected)
    }

    @Test(arguments: [
        "seek", "seek x", "seek nan", "seek 5 fast", "add", "add audio.volume x", "cycle", "cycle audio.mute left", "play now",
        "frame-step 0", "frame-step 2", "frame-step -2", "frame-step 1.0", "frame-step x", "frame-step 1 1",
    ])
    func invalidArguments(line: String) async throws {
        let player = PlayerController()
        let command = try #require(InputCommand(parsing: line))
        await #expect(throws: CommandError.invalidArguments(command.description)) { try await player.execute(command) }
    }

    /// The help text of `flow --list-commands` and MCP `command`: the name, then the arguments' syntax.
    @Test func builtinCommandsHaveUsageAndSummary() {
        #expect(CommandDescriptor.builtins.map(\.usage) == [
            "seek <seconds> [relative|absolute] [exact|keyframe]", "add <property> [<amount>]", "cycle <property> [up|down]", "play", "pause",
            "stop", "frame-step [<frames>]",
        ])
        #expect(CommandDescriptor.builtins.allSatisfy { !$0.summary.isEmpty })
    }

    @Test func commandLinesRunTheTypedCommands() async throws {
        let player = PlayerController()
        var seeks: [SeekRequest] = []
        player.register(.seek) { seeks.append($0) }
        for line in ["seek -5", "add audio.volume -30", "add audio.volume", "cycle audio.mute", "cycle playback.rate down"] {
            try await player.execute(#require(InputCommand(parsing: line)))
        }
        #expect(seeks == [SeekRequest(by: MediaTime(seconds: -5))])
        #expect(player.value(of: .audioVolume) == 71)
        #expect(player.value(of: .audioMute))
        #expect(player.value(of: .playbackRate) == 0.75)
        // Known to the catalog but no handler without an engine.
        await #expect(throws: CommandError.unknownCommand("play")) { try await player.execute(InputCommand("play")) }
        await #expect(throws: CommandError.unknownCommand("frobnicate")) { try await player.execute(InputCommand("frobnicate")) }
        await #expect(throws: PropertyError.unknown("no.such")) { try await player.execute(InputCommand("cycle", ["no.such"])) }
    }

    /// The path flow -c and MCP `command` take: the line parsed, then `execute(_:)` as a key binding.
    @Test func linesRunAsKeyBindings() async throws {
        let player = PlayerController()
        try await player.execute(line: "  cycle video.rotate  ")
        #expect(player.value(of: .videoRotate) == 90)
        await #expect(throws: CommandError.empty) { try await player.execute(line: " ") }
        await #expect(throws: CommandError.invalidArguments("cycle audio.mute left")) { try await player.execute(line: "cycle audio.mute left") }
    }

    @Test(arguments: [
        (CommandError.empty as any Error, "empty command"),
        (CommandError.unknownCommand("x"), "unknown command: x"),
        (CommandError.invalidArguments("seek x"), "invalid arguments: seek x"),
        (PropertyError.unknown("x"), "unknown property: x"),
        (PropertyError.readOnly("x"), "read-only property: x"),
        (PropertyError.invalidValue("x"), "invalid value for x"),
        (PlayerError(.notLoaded), "notLoaded: No file is open."),
        (PlayerError(.cannotOpen, detail: "missing"), "cannotOpen: The file can’t be opened. (missing)"),
        (CancellationError(), "cancelled"),
    ])
    func failureMessages(error: any Error, expected: String) {
        #expect(failureMessage(for: error) == expected)
    }
}
