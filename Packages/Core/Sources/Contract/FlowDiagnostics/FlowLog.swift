public import os

/// `os.Logger` instances grouped by subsystem and category (docs/architecture.md#observability).
///
/// ```swift
/// FlowLog.demux.failure(.error, "open failed", error)
/// FlowLog.demux.publish(.default, "opened \(name)")
/// let log = FlowLog.logger(module: "FlowVideoToolbox")
/// ```
public enum FlowLog {
    /// Subsystem of every core logger and signposter.
    public static let subsystem = "Flow"

    public enum Category: String, Sendable, CaseIterable {
        case engine, demux, decode, audio, render, graph, command, modules, settings
    }

    public static let engine = logger(.engine)
    public static let demux = logger(.demux)
    public static let decode = logger(.decode)
    public static let audio = logger(.audio)
    public static let render = logger(.render)
    public static let graph = logger(.graph)
    public static let command = logger(.command)
    public static let modules = logger(.modules)
    public static let settings = logger(.settings)

    public static func logger(_ category: Category) -> Logger {
        Logger(subsystem: subsystem, category: category.rawValue)
    }

    /// Logger for a module; its name becomes the category.
    public static func logger(module name: String) -> Logger {
        Logger(subsystem: subsystem, category: name)
    }
}

// Out of line: a `Logger` call with interpolations inlines its argument packing at every call site.
extension Logger {
    /// Logs `message` as public text.
    @inline(never)
    public func publish(_ level: OSLogType, _ message: String) {
        log(level: level, "\(message, privacy: .public)")
    }

    /// Logs "`context`: `error`" as public text.
    @inline(never)
    public func failure(_ level: OSLogType, _ context: String, _ error: any Error) {
        log(level: level, "\(context, privacy: .public): \(String(describing: error), privacy: .public)")
    }
}
