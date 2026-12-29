@testable import FlowController
import FlowMedia
import FlowPlayerAPI
import Observation
import Testing

@MainActor
struct InputTests {
    /// docs/getting-started.md#keyboard-shortcuts: the defaults users know.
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

    /// Quotes keep spaces and `#`; a key is never quoted. Lines without quotes read as before quoting.
    @Test func confReadsQuotedWords() {
        let text = #"""
        x set sub.font "Hiragino Sans"  # font
        " set sub.font '#2' # quote key
        y set sub.font "unclosed
        z seek 5#x C:\dir
        """#
        let parsed = InputBinding.list(parsing: text)
        #expect(parsed.bindings == [
            InputBinding(KeyChord("x"), InputCommand("set", ["sub.font", "Hiragino Sans"])),
            InputBinding(KeyChord("\""), InputCommand("set", ["sub.font", "#2"])),
            InputBinding(KeyChord("z"), InputCommand("seek", ["5#x", #"C:\dir"#])),
        ])
        #expect(parsed.invalidLines == [3])
        let document = InputConfDocument(parsing: text)
        #expect(document.lines.map { $0.command.map { String(text[$0]) } } == [
            #"set sub.font "Hiragino Sans""#, "set sub.font '#2'", nil, #"seek 5#x C:\dir"#,
        ])
        #expect(document.lines.map { $0.key.map { String(text[$0]) } } == ["x", "\"", "y", "z"])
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
        "seek", "seek x", "seek nan", "seek 5 fast", "set", "set audio.volume", "set audio.volume 1 2", "add", "add audio.volume x", "cycle",
        "cycle audio.mute left",
        "play now",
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
            "seek <seconds> [relative|absolute] [exact|keyframe]", "set <property> <value>", "add <property> [<amount>]",
            "cycle <property> [up|down]", "play", "pause", "stop", "frame-step [<frames>]",
        ])
        #expect(CommandDescriptor.builtins.allSatisfy { !$0.summary.isEmpty })
    }

    @Test(arguments: [
        ("set audio.volume 50", "audio.volume"), ("add sub.delay -0.1", "sub.delay"), ("cycle audio.mute", "audio.mute"),
        ("set audio.volume", nil), ("seek 5", nil), ("pause", nil), ("module.reset 1", nil),
    ] as [(String, String?)])
    func changedProperty(line: String, property: String?) throws {
        #expect(try #require(InputCommand(parsing: line)).changedProperty == property)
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
        await #expect(throws: CommandError.empty) { try await player.execute(line: "  # comment") }
        await #expect(throws: CommandError.invalidArguments(#"set sub.font "a b"#)) { try await player.execute(line: #" set sub.font "a b "#) }
        try await player.execute(line: #"set "video.rotate" '180' # turn"#)
        #expect(player.value(of: .videoRotate) == 180)
    }

    @Test(arguments: [
        ("seek -5", ["seek", "-5"]),
        (#"set sub.font "Hiragino Sans""#, ["set", "sub.font", "Hiragino Sans"]),
        (#"set x "a\"b\\c\n\t\r" ''"#, ["set", "x", "a\"b\\c\n\t\r", ""]),
        (#"set x 'a "b" \n'"#, ["set", "x", #"a "b" \n"#]),
        (##"set x "# not a comment" # comment"##, ["set", "x", "# not a comment"]),
        (#"set x a#b C:\dir a"b"#, ["set", "x", "a#b", #"C:\dir"#, #"a"b"#]),
        ("# comment", []),
        ("", []),
    ])
    func wordsSplitAtSpacesOutsideQuotes(line: String, expected: [String]) {
        #expect(InputCommand.words(in: Substring(line))?.map(\.text) == expected)
    }

    @Test(arguments: [#"set x "a"#, "set x 'a", #"set x "\x""#, #"set x "a\"#, #"set x "a"b"#, "set x 'a'b"])
    func unclosedQuotesAndUnknownEscapesDoNotParse(line: String) {
        #expect(InputCommand.words(in: Substring(line)) == nil)
        #expect(InputCommand(parsing: line) == nil)
    }

    @Test func wordsKnowWhereTheyAre() throws {
        let line = #"  set "a b"  c "#
        let words = try #require(InputCommand.words(in: Substring(line)))
        #expect(words.map { String(line[$0.range]) } == ["set", #""a b""#, "c"])
    }

    /// `description` quotes what would not read back, so input.conf and error messages hold any argument.
    @Test(arguments: [
        InputCommand("seek", ["-5"]),
        InputCommand("set", ["sub.font", "Hiragino Sans"]),
        InputCommand("set", ["x", ""]),
        InputCommand("set", ["x", "#1", "'a'", #""b""#, #"C:\dir"#, #"a"b"#, "a#b"]),
        InputCommand("set", ["x", "tab\tline\nreturn\r\r\nend", #"both "\""#]),
        InputCommand("a b", ["c"]),
    ])
    func descriptionsReadBack(command: InputCommand) {
        #expect(InputCommand(parsing: command.description) == command)
        #expect(InputBinding(parsing: "x \(command)") == InputBinding(KeyChord("x"), command))
    }

    @Test func descriptionsQuoteOnlyWhatNeedsIt() {
        #expect(InputCommand("seek", ["-5", #"C:\dir"#, "a#b"]).description == #"seek -5 C:\dir a#b"#)
        #expect(InputCommand("set", ["x", "a b", "#1", "", #"say "hi"\"#]).description == ##"set x "a b" "#1" "" "say \"hi\"\\""##)
    }

    @Test(arguments: [
        ("set playback.paused yes", PropertyValue.bool(true)), ("set playback.paused true", .bool(true)),
        ("set audio.mute no", .bool(false)), ("set audio.mute false", .bool(false)),
        ("set audio.volume 42.5", .double(42.5)), ("set audio.volume 150", .double(100)), ("set playback.rate 2", .double(2)),
        ("set video.rotate 270", .int(270)), ("set video.contrast -500", .int(-100)),
        ("set video.sync audio", .string("audio")), ("set render.scale auto", .string("auto")),
        ("set sub.track 2", .int(2)), ("set sub.track no", .null), ("set sub.track null", .null),
    ])
    func setDecodesTextByType(line: String, expected: PropertyValue) async throws {
        let player = PlayerController()
        try await player.execute(line: "set sub.track 1")
        let command = try #require(InputCommand(parsing: line))
        try await player.execute(command)
        #expect(player.value(ofProperty: command.arguments[0]) == expected)
    }

    @Test(arguments: [
        ("set no.such 1", PropertyError.unknown("no.such")),
        ("set playback.position 5", .readOnly("playback.position")),
        ("set render.frame-nodes []", .notText("render.frame-nodes")),
        ("set playback.paused 1", .invalidValue("playback.paused")), ("set playback.paused Yes", .invalidValue("playback.paused")),
        ("set audio.volume loud", .invalidValue("audio.volume")), ("set audio.volume nan", .invalidValue("audio.volume")),
        ("set audio.volume inf", .invalidValue("audio.volume")), ("set video.rotate 1.5", .invalidValue("video.rotate")),
        ("set video.rotate 45", .invalidValue("video.rotate")), ("set video.sync fast", .invalidValue("video.sync")),
        ("set sub.track x", .invalidValue("sub.track")), (#"set render.scale """#, .invalidValue("render.scale")),
    ])
    func setRejects(line: String, error: PropertyError) async {
        let player = PlayerController()
        await #expect(throws: error) { try await player.execute(line: line) }
    }

    @Test(arguments: [
        (CommandError.empty as any Error, "empty command"),
        (CommandError.unknownCommand("x"), "unknown command: x"),
        (CommandError.invalidArguments("seek x"), "invalid arguments: seek x"),
        (PropertyError.unknown("x"), "unknown property: x"),
        (PropertyError.readOnly("x"), "read-only property: x"),
        (PropertyError.invalidValue("x"), "invalid value for x"),
        (PropertyError.notText("x"), "not settable as text: x"),
        (PlayerError(.notLoaded), "notLoaded: No file is open."),
        (PlayerError(.cannotOpen, detail: "missing"), "cannotOpen: The file can’t be opened. (missing)"),
        (CancellationError(), "cancelled"),
    ])
    func failureMessages(error: any Error, expected: String) {
        #expect(failureMessage(for: error) == expected)
    }
}
