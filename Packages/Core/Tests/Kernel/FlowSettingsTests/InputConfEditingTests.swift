@testable import FlowSettings
import FlowController
import FlowPlayerAPI
import Testing

/// Editing input.conf keeps the rest of the text, as settings.json edits do.
struct InputConfEditingTests {
    static let seek = InputCommand("seek", ["30"])

    @Test(arguments: [
        // Replaces the command of the key's last line, keeping the key as written, spacing, and comments.
        ("right  seek 5  # five\nRIGHT seek 10\n", "right  seek 5  # five\nRIGHT seek 30\n"),
        ("# x\n  RIGHT\tseek 5 # five", "# x\n  RIGHT\tseek 30 # five"),
        ("RIGHT ignore\n", "RIGHT seek 30\n"),
        // Adds a line at the end; lines that do not parse stay.
        ("RIGHT\nm cycle audio.mute", "RIGHT\nm cycle audio.mute\nRIGHT seek 30\n"),
        ("", "RIGHT seek 30\n"),
        ("\n", "\nRIGHT seek 30\n"),
    ])
    func bindsKeepingTheRest(text: String, expected: String) {
        #expect(InputConfDocument(parsing: text).binding(KeyChord("RIGHT"), to: Self.seek) == expected)
    }

    @Test func removesEveryLineOfTheKey() {
        let text = "# keep\nRIGHT seek 5 # five\nm ignore\nright seek 10"
        #expect(InputConfDocument(parsing: text).removingBindings(of: KeyChord("RIGHT")) == "# keep\nm ignore\n")
        #expect(InputConfDocument(parsing: text).removingBindings(of: KeyChord("x")) == text)
    }
}
