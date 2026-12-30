public import Foundation

/// A `flow://install` link: a module of Community Modules to install once the user confirms (docs/cli.md#install-a-module).
///
/// ```swift
/// InstallRequest(url: URL(string: "flow://install?id=com.example.hello")!)?.id // "com.example.hello"
/// ```
public struct InstallRequest: Sendable, Equatable {
    /// The module's id, reverse DNS.
    public let id: String

    /// `nil` unless `url` is a `flow://install` link with an `id`. Unknown parameters are ignored.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == OpenRequest.scheme, url.host()?.lowercased() == "install",
              let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.last(where: { $0.name == "id" })?.value,
              // Any web page writes it and an alert may show it, so only what an id can hold, never a sentence.
              (1...255).contains(id.utf8.count), id.unicodeScalars.allSatisfy(Self.allowed.contains)
        else { return nil }
        self.id = id
    }

    private static let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-.")
}
