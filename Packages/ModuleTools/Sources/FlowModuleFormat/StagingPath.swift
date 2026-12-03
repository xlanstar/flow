public import Foundation

/// Checks that an extracted `.flowmodule` stays inside its directory.
public enum StagingPath {
    /// Throws for an archive entry name that is absolute or has a `..` component. It cannot see symlinks: an entry below
    /// an earlier symlink entry (`Contents/x` → `../..`, then `Contents/x/evil`) is written through the link, so the
    /// extractor also rejects entries under a symlink entry.
    public static func checkEntry(_ name: String) throws(ModuleFormatError) {
        guard !name.hasPrefix("/"), !name.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
            throw .unsafePath(name)
        }
    }

    /// Throws for a symlink under `root` with an absolute target, or one that does not resolve to a path inside `root`,
    /// through any other symlinks. Dangling links are rejected too: what they would resolve to depends on links that
    /// may be added later.
    public static func checkTree(at root: URL) throws(ModuleFormatError) {
        let root = root.standardizedFileURL
        guard let realRoot = realPath(root), let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw .unsafePath(".")
        }
        for case let url as URL in entries {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { continue }
            let path = relativePath(of: url, in: root)
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path), !target.hasPrefix("/"), let resolved = realPath(url),
                  resolved.starts(with: realRoot) else { throw .unsafePath(path) }
        }
    }

    /// The components of `url`'s path with every symlink resolved; `nil` if it does not exist.
    static func realPath(_ url: URL) -> [String]? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(filePath: String(cString: path)).pathComponents
    }

    /// `url`'s path below `root`, e.g. `Contents/MacOS/Module.dylib`; either may have its symlinks resolved.
    static func relativePath(of url: URL, in root: URL) -> String {
        let components = url.standardizedFileURL.pathComponents
        for rootComponents in [root.standardizedFileURL.pathComponents, realPath(root)].compactMap(\.self)
            where components.starts(with: rootComponents) {
            return components.dropFirst(rootComponents.count).joined(separator: "/")
        }
        return url.path
    }
}
