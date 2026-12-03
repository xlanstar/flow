public import Foundation

/// Imports a file the user picks for a `.file` parameter of a node type, e.g. a VapourSynth script: copies it where the
/// type's `NodeType.files(for:)` lists it and returns its name. Only frontends call it, from an open panel or a drop,
/// so MCP, the CLI, and `flow://` can name imported files but never import a path (docs/architecture/modules.md#module-ui).
public struct NodeFileImporter {
    /// `NodeType.id`.
    public let nodeType: String
    /// The `.file` parameter's name.
    public let parameter: String
    private let copy: @MainActor (URL) throws -> String

    /// - Parameter copy: Copies the file at the URL, e.g. into `ModuleContext.storage`, and returns the name it takes,
    ///   one path component not starting with `.`.
    public init(nodeType: String, parameter: String, copy: @escaping @MainActor (URL) throws -> String) {
        self.nodeType = nodeType
        self.parameter = parameter
        self.copy = copy
    }

    /// The imported file's name; through `ModuleViewCatalog.fileImporters`, `render.node-types` lists it on return.
    @MainActor
    public func importFile(_ url: URL) throws -> String {
        try copy(url)
    }
}
