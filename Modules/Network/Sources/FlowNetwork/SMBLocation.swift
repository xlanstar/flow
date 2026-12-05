import Foundation

/// What an `smb://[domain;][user[:password]@]host[:port]/share/path` URL names (docs/architecture/modules.md#network).
struct SMBLocation: Equatable, Sendable {
    var host: String
    var port: Int?
    var share: String
    /// The file within the share, `/`-separated, without a leading `/`.
    var path: String
    var domain: String?
    var user: String?
    var password: String?
}

extension SMBLocation {
    /// `nil` unless `url` names a file in a share.
    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "smb", let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        let components = url.path(percentEncoded: false).split(separator: "/")
        guard components.count >= 2, !url.hasDirectoryPath else { return nil }
        self.host = host
        port = url.port
        share = String(components[0])
        path = components.dropFirst().joined(separator: "/")
        if let user = url.user(percentEncoded: false), !user.isEmpty {
            // `DOMAIN;user`, as Finder and Samba write it.
            if let separator = user.firstIndex(of: ";") {
                domain = String(user[..<separator])
                self.user = String(user[user.index(after: separator)...])
            } else {
                self.user = user
            }
        }
        password = url.password(percentEncoded: false)
    }

    /// libsmb2's server argument: the host, bracketed if IPv6, and the port if the URL has one.
    var server: String {
        let host = host.contains(":") ? "[\(host)]" : host
        return port.map { "\(host):\($0)" } ?? host
    }
}
