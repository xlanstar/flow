import Foundation

/// `flow`'s end of the command socket.
public enum CommandClient {
    /// Long enough for a command that waits on the engine, e.g. a seek in a slow file.
    static let timeout = 30
    /// The longest command line Flow reads, in UTF-8 bytes; Flow replies `command too long` to a longer one.
    public static var maximumLength: Int { CommandChannel.maximumLength }
    /// Messages may quote the command, e.g. `invalid arguments: <line>`.
    static let maximumReplyLength = 4 * CommandChannel.maximumLength

    /// Returns once Flow ran `line`, in input.conf syntax (`seek 10`).
    public static func run(_ line: String, path: String? = nil) throws(CommandClientError) {
        guard let address = CommandChannel.address(path ?? CommandChannel.socketPath) else { throw .notRunning }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .io(POSIXError.current.localizedDescription) }
        defer { close(fd) }
        guard CommandChannel.withAddress(address, { connect(fd, $0, $1) }) == 0 else {
            // No file, or a file no Flow listens on.
            if errno == ENOENT || errno == ECONNREFUSED { throw .notRunning }
            throw .io(POSIXError.current.localizedDescription)
        }
        CommandChannel.configure(fd, timeout: timeout)
        guard CommandChannel.writeLine(line, to: fd), let reply = try? CommandChannel.readLine(fd, maximumLength: maximumReplyLength) else {
            throw .io("no reply from Flow")
        }
        guard reply != CommandChannel.ok else { return }
        throw .failed(reply.hasPrefix(CommandChannel.errorPrefix) ? String(reply.dropFirst(CommandChannel.errorPrefix.count)) : reply)
    }
}

public enum CommandClientError: Error, Equatable, CustomStringConvertible {
    case notRunning
    /// Flow could not run the command; its message.
    case failed(String)
    case io(String)

    public var description: String {
        switch self {
        case .notRunning: "Flow is not running"
        case .failed(let message), .io(let message): message
        }
    }
}
