public import FlowModuleAPI
public import Foundation

/// Clips from `scripts/make-fixtures.sh` in `Benchmarks/Corpus/Generated/`.
public enum Fixtures {
    // Packages/Core/Sources/Development/FlowTestSupport/Fixtures.swift → repo root.
    public static let directory = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Benchmarks/Corpus/Generated")

    /// Throws `FixtureError` when the clip has not been generated.
    public static func url(_ name: String) throws(FixtureError) -> URL {
        let url = directory.appending(path: name)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { throw FixtureError(name: name) }
        return url
    }

    public static func data(_ name: String) throws -> Data {
        try Data(contentsOf: url(name))
    }
}

public struct FixtureError: Error, CustomStringConvertible {
    public let name: String
    public var description: String { "Missing fixture \(name); run scripts/make-fixtures.sh" }
}

/// In-memory `MediaSource`, so tests can corrupt or truncate bytes.
public struct MemorySource: MediaSource {
    public let data: Data
    public let url: URL
    public var isSeekable: Bool { true }
    public var length: Int64? { Int64(data.count) }

    public init(data: Data, name: String = "memory.mp4") {
        self.data = data
        url = URL(filePath: "/memory/\(name)")
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset < data.count else { return 0 }
        let count = min(buffer.count, data.count - Int(offset))
        data.copyBytes(to: buffer.bindMemory(to: UInt8.self), from: Int(offset)..<(Int(offset) + count))
        return count
    }
}

/// A `MediaOpener` for single-file media; every open fails.
public struct NoMediaOpener: MediaOpener {
    public init() {}

    public func open(_ url: URL) throws -> any MediaSource { throw CocoaError(.fileNoSuchFile) }
}
