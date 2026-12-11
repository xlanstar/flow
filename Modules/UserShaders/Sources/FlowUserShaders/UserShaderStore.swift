import FlowModuleAPI
import Foundation

/// Imported shaders: `.glsl` and `.metal` files in the module's storage, named by their file name
/// (docs/architecture/modules.md#usershaders). Only the editor imports, from an open panel or a drop; node types name
/// files here, never paths, since MCP, the CLI, and `flow://` write `render.display-nodes`.
struct UserShaderStore: Sendable {
    let storage: any ModuleStorage

    static let fileExtensions = UserShaderLanguage.allCases.map(\.rawValue)

    /// A file name that stays in the module's directory.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix(".")
    }

    /// Copies `url` in under its file name, replacing an earlier import of that name; returns the name and the shader.
    /// Throws if it is not a `.glsl` or `.metal` file, or does not parse.
    func importShader(from url: URL) throws -> (name: String, shader: UserShader) {
        let name = url.lastPathComponent
        guard Self.isValidName(name), let language = UserShaderLanguage(fileExtension: url.pathExtension) else {
            throw UserShaderBuildError.unsupported("\(name), not a .glsl or .metal file,")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        let shader = try UserShader(parsing: text, language: language)
        let destination = try storage.directory().appending(path: name)
        try Data(text.utf8).write(to: destination, options: .atomic)
        return (name, shader)
    }

    /// Names of the imported shaders, sorted.
    func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: storage.directory().path)
            .filter { UserShaderLanguage(fileExtension: ($0 as NSString).pathExtension) != nil && Self.isValidName($0) }
            .sorted()
    }

    func remove(_ name: String) throws {
        guard Self.isValidName(name) else { throw UserShaderBuildError.notImported(name) }
        try FileManager.default.removeItem(at: storage.directory().appending(path: name))
    }

    /// When the imported shader `name` was last written; `nil` if it is not there.
    func modificationDate(of name: String) -> Date? {
        guard Self.isValidName(name), let url = try? storage.directory().appending(path: name) else { return nil }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// The imported shader `name`, parsed.
    func shader(named name: String) throws -> UserShader {
        guard Self.isValidName(name), let language = UserShaderLanguage(fileExtension: (name as NSString).pathExtension) else {
            throw UserShaderBuildError.notImported(name)
        }
        let url = try storage.directory().appending(path: name)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw UserShaderBuildError.notImported(name) }
        return try UserShader(parsing: text, language: language)
    }
}
