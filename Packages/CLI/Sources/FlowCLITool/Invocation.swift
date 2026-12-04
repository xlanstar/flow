import FlowCLI
import Foundation

/// What `flow` was asked to do (docs/cli.md).
enum Invocation: Equatable {
    case help
    case open(OpenRequest)
    /// A command line in input.conf syntax for the running Flow.
    case command(String)

    static let usage = """
    Usage: flow [options] <file|url>
           flow -c <command> [<argument>...]

    Opens a file or URL in Flow, replacing what it plays; launches Flow if it is not running.

      --start=<time>  Start at [[hh:]mm:]ss[.ms] instead of the resume point
      --pause         Stop at the first frame
      --fullscreen    Enter full screen
      -c, --command   Run a command in the running Flow, as in input.conf: seek -10, add audio.volume 5
      -h, --help      Show this help
    """

    /// Relative paths resolve against `currentDirectory`.
    init(arguments: [String], currentDirectory: URL) throws(UsageError) {
        if let first = arguments.first, first == "-c" || first == "--command" {
            // The rest is the command, so its arguments may start with "-" (`seek -10`).
            let line = arguments.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { throw UsageError("--command needs a command") }
            // Flow reads one line: the rest would be dropped without an error.
            guard !line.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\t" }) else {
                throw UsageError("--command must be one line without control characters")
            }
            guard line.utf8.count <= CommandClient.maximumLength else {
                throw UsageError("--command is longer than \(CommandClient.maximumLength) bytes")
            }
            self = .command(line)
        } else if let request = try Self.openRequest(arguments, currentDirectory: currentDirectory) {
            self = .open(request)
        } else {
            self = .help
        }
    }

    /// `nil` for help. Options may follow the file; `--` ends them.
    private static func openRequest(_ arguments: [String], currentDirectory: URL) throws(UsageError) -> OpenRequest? {
        var request = OpenRequest(media: currentDirectory)
        var media: [String] = []
        var arguments = arguments[...]
        var optionsEnded = false
        while let argument = arguments.popFirst() {
            guard !optionsEnded, argument.hasPrefix("-"), argument != "-" else {
                media.append(argument)
                continue
            }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            let value = parts.count > 1 ? String(parts[1]) : nil
            switch name {
            case "--": optionsEnded = true
            case "-h", "--help": return nil
            case "--start": request.start = try seconds(value ?? arguments.popFirst())
            case "--pause", "--fullscreen":
                guard value == nil else { throw UsageError("\(name) takes no value") }
                if name == "--pause" { request.paused = true } else { request.fullScreen = true }
            case "-c", "--command": throw UsageError("--command must come first")
            default: throw UsageError("unknown option: \(name)")
            }
        }
        guard let path = media.first else { throw UsageError("no file or URL") }
        guard media.count == 1 else { throw UsageError("one file or URL at a time") }
        request.media = Self.media(path, currentDirectory: currentDirectory)
        return request
    }

    /// `[[hh:]mm:]ss[.ms]` in seconds, as mpv's `--start`.
    static func seconds(_ text: String?) throws(UsageError) -> Double {
        guard let text else { throw UsageError("--start needs a time") }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        // `Double` alone also reads "inf", "nan", "-1", and hexadecimal.
        guard (1...3).contains(parts.count), let last = parts.last, last.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let seconds = Double(last)
        else { throw UsageError("invalid time: \(text)") }
        var total = 0.0
        for part in parts.dropLast() {
            guard let value = UInt(part) else { throw UsageError("invalid time: \(text)") }
            total = total * 60 + Double(value)
        }
        return total * 60 + seconds
    }

    /// A URL if `text` has a scheme and `://`, else a path.
    static func media(_ text: String, currentDirectory: URL) -> URL {
        if text.contains("://"), let url = URL(string: text), url.scheme != nil {
            return url
        }
        let path = (text as NSString).expandingTildeInPath
        return URL(filePath: path, relativeTo: currentDirectory).absoluteURL.standardizedFileURL
    }
}

/// An invalid invocation; exits 64 (`EX_USAGE`) with the message.
struct UsageError: Error, Equatable, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
