import Darwin
public import FlowModuleAPI
import Foundation
import Synchronization

/// Local file read with `pread`, so concurrent readers never share a file offset.
final class FileSource: MediaSource {
    let url: URL
    let isSeekable: Bool
    let length: Int64?
    private let descriptor: Int32
    /// A `pread` in progress cannot be interrupted; the next one throws.
    private let cancelled = Atomic<Bool>(false)

    /// Control plane; blocks on `open`.
    init(url: URL) throws(FileSourceError) {
        guard url.isFileURL else { throw .notAFileURL(url) }
        let path = url.path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw .posix(errno, path: path) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw .posix(code, path: path)
        }
        guard info.st_mode & S_IFMT != S_IFDIR else {
            close(descriptor)
            throw .posix(EISDIR, path: path)
        }
        // pread needs a regular file; pipes and sockets report ESPIPE.
        let isRegular = info.st_mode & S_IFMT == S_IFREG
        self.url = url
        self.descriptor = descriptor
        isSeekable = isRegular
        length = isRegular ? Int64(info.st_size) : nil
    }

    deinit {
        close(descriptor)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        if cancelled.load(ordering: .relaxed) { throw FileSourceError.cancelled }
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
        while true {
            let count = pread(descriptor, base, buffer.count, off_t(offset))
            if count >= 0 { return count }
            if errno != EINTR { throw FileSourceError.posix(errno, path: url.path(percentEncoded: false)) }
        }
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

enum FileSourceError: Error, Sendable, Equatable, CustomStringConvertible {
    case notAFileURL(URL)
    case posix(Int32, path: String)
    case cancelled

    var description: String {
        switch self {
        case .cancelled: "cancelled"
        case .notAFileURL(let url): "not a file URL: \(url.absoluteString)"
        case .posix(let code, let path): "\(path): \(String(cString: strerror(code)))"
        }
    }
}

/// `MediaSourceFactory` for `file` URLs.
struct FileSourceFactory: MediaSourceFactory {
    var id: String { "file" }
    var schemes: Set<String> { ["file"] }

    func open(_ url: URL) throws -> any MediaSource {
        try FileSource(url: url)
    }
}

/// Registers `FileSourceFactory`.
public final class FileModule: FlowModule {
    public static let id = "dev.lanstar.flow.file"
    public static let name = "File"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(FileSourceFactory())
    }

    @MainActor
    public func deactivate() {}
}
