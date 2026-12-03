public import FlowPlayerAPI
public import Foundation

/// Files a module imports into its storage for a string-array Property that names the ones to use, in order, e.g. user
/// shaders for `render.user-shaders`: the settings window lists them to check, reorder, import, and remove
/// (docs/architecture/modules.md#module-ui). As through `NodeFileImporter`, only frontends import, from an open panel or
/// a drop, so MCP, the CLI, and `flow://` name imported files but never import a path.
public struct ModuleFileList {
    /// An imported file as the list shows it.
    public struct File: Sendable, Equatable {
        /// What the Property lists.
        public var name: String
        /// Short labels, not translated, e.g. a shader's `//!HOOK`s.
        public var tags: [String]
        /// What the frontend edits for it, e.g. a shader's `//!PARAM`s.
        public var parameters: [NodeParameter]

        public init(name: String, tags: [String] = [], parameters: [NodeParameter] = []) {
            self.name = name
            self.tags = tags
            self.parameters = parameters
        }
    }

    /// The string-array Property naming the files to use, e.g. `render.user-shaders`.
    public let property: String
    /// What the open panel and drops take, e.g. `["glsl", "metal"]`.
    public let fileExtensions: [String]
    private let list: @MainActor () throws -> [File]
    private let copy: @MainActor (URL) throws -> String
    private let delete: @MainActor (String) throws -> Void
    private let readProblems: @MainActor () -> [String: String]
    private let readDirectory: (@MainActor () throws -> URL)?

    /// - Parameters:
    ///   - files: The imported files, sorted by name.
    ///   - importFile: Copies the file at the URL, e.g. into `ModuleContext.storage`, replacing one of the same name,
    ///     and returns its name, one path component not starting with `.`; throws an error saying why it cannot.
    ///   - remove: Deletes the imported file.
    ///   - problems: Why files the Property names are not used, by name (short English), e.g. a shader that does not
    ///     compile; frontends read it again while they show the list.
    ///   - directory: Where the files are, made on the call, for Show in Finder; `nil` hides the button.
    public init(
        property: String,
        fileExtensions: [String],
        files: @escaping @MainActor () throws -> [File],
        importFile: @escaping @MainActor (URL) throws -> String,
        remove: @escaping @MainActor (String) throws -> Void,
        problems: @escaping @MainActor () -> [String: String],
        directory: (@MainActor () throws -> URL)? = nil
    ) {
        self.property = property
        self.fileExtensions = fileExtensions
        list = files
        copy = importFile
        delete = remove
        readProblems = problems
        readDirectory = directory
    }

    /// Whether `directory()` has one to show.
    public var hasDirectory: Bool {
        readDirectory != nil
    }

    @MainActor
    public func files() throws -> [File] {
        try list()
    }

    /// The imported file's name.
    @MainActor
    public func importFile(_ url: URL) throws -> String {
        try copy(url)
    }

    @MainActor
    public func remove(_ name: String) throws {
        try delete(name)
    }

    @MainActor
    public func problems() -> [String: String] {
        readProblems()
    }

    /// The files' directory, made if missing; `nil` if the module names none.
    @MainActor
    public func directory() throws -> URL? {
        try readDirectory?()
    }
}
