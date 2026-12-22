import Foundation

/// The license a module carries: most, MIT among them, require their notice in every copy, also of what the module
/// includes, e.g. weights.
enum LicenseFile {
    static let names = ["LICENSE", "LICENSE.txt", "LICENSE.md"]

    /// Those in `directory`: a project's root, or a bundle's `Contents/Resources/`.
    static func files(in directory: URL) -> [URL] {
        names.map { directory.appending(path: $0, directoryHint: .notDirectory) }.filter { file in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
    }

    /// What to say of the bundle at `bundle` if it carries none.
    static func warning(for bundle: URL) -> String? {
        guard files(in: bundle.appending(path: "Contents/Resources", directoryHint: .isDirectory)).isEmpty else { return nil }
        return """
        no LICENSE in Contents/Resources, whose notice most licenses require in every copy; \
        flow-module build copies the project's \(names.dropLast().joined(separator: ", ")), or \(names[names.count - 1])
        """
    }
}
