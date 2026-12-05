public import FlowModuleAPI
import Foundation

/// `MediaSourceFactory` for `http` and `https` URLs; `open` sends nothing, `HTTPSource.connect()` does.
struct HTTPSourceFactory: MediaSourceFactory {
    var configuration = HTTPSource.Configuration()

    var id: String { "http" }
    var schemes: Set<String> { ["http", "https"] }

    func open(_ url: URL) throws -> any MediaSource {
        HTTPSource(url: url, configuration: configuration)
    }
}

/// `MediaSourceFactory` for WebDAV's `dav` and `davs` URLs, which `HTTPSource` reads as HTTP and HTTPS.
struct WebDAVSourceFactory: MediaSourceFactory {
    var configuration = HTTPSource.Configuration()

    var id: String { "webdav" }
    var schemes: Set<String> { ["dav", "davs"] }

    func open(_ url: URL) throws -> any MediaSource {
        HTTPSource(url: url, configuration: configuration)
    }
}

/// Registers network `MediaSource`s: HTTP(S) and WebDAV (docs/architecture/modules.md#network).
public final class NetworkModule: FlowModule {
    public static let id = "dev.lanstar.flow.network"
    public static let name = "Network"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(HTTPSourceFactory())
        try context.components.register(WebDAVSourceFactory())
    }

    @MainActor
    public func deactivate() {}
}
