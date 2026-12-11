public import FlowPlayerAPI
public import Foundation

/// Files a module imports into its storage, each a node type users add to a list, e.g. user shaders: the settings window
/// lists them to add, import, and remove (docs/architecture/modules.md#module-ui). As through `NodeFileImporter`, only
/// frontends import, from an open panel or a drop, so MCP, the CLI, and `flow://` name imported files but never import a
/// path.
public struct ModuleFileList {
    /// An imported file as the list shows it.
    public struct File: Sendable, Equatable {
        /// Its file name.
        public var name: String
        /// The id of the node type the module registers for it, e.g. `user-shader.<name>`.
        public var nodeType: String
        /// Short labels, not translated, e.g. a shader's `//!HOOK`s.
        public var tags: [String]
        /// Its node type's parameters, e.g. a shader's `//!PARAM`s.
        public var parameters: [NodeParameter]

        public init(name: String, nodeType: String, tags: [String] = [], parameters: [NodeParameter] = []) {
            self.name = name
            self.nodeType = nodeType
            self.tags = tags
            self.parameters = parameters
        }
    }

    /// What the open panel and drops take, e.g. `["glsl", "metal"]`.
    public let fileExtensions: [String]
    private let list: @MainActor () throws -> [File]
    private let copy: @MainActor (URL) throws -> String
    private let delete: @MainActor (String) throws -> Void
    private let readDirectory: (@MainActor () throws -> URL)?

    /// - Parameters:
    ///   - files: The imported files, sorted by name.
    ///   - importFile: Copies the file at the URL, e.g. into `ModuleContext.storage`, replacing one of the same name,
    ///     registers its node type (again, for one replaced), and returns its name, one path component not starting
    ///     with `.`; throws an error saying why it cannot.
    ///   - remove: Deletes the imported file; its node type goes with it.
    ///   - directory: Where the files are, made on the call, for Show in Finder; `nil` hides the button.
    public init(
        fileExtensions: [String],
        files: @escaping @MainActor () throws -> [File],
        importFile: @escaping @MainActor (URL) throws -> String,
        remove: @escaping @MainActor (String) throws -> Void,
        directory: (@MainActor () throws -> URL)? = nil
    ) {
        self.fileExtensions = fileExtensions
        list = files
        copy = importFile
        delete = remove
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

    /// The files' directory, made if missing; `nil` if the module names none.
    @MainActor
    public func directory() throws -> URL? {
        try readDirectory?()
    }
}
