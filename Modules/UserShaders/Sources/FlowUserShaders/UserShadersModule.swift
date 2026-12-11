public import FlowModuleAPI
import FlowModuleUI
public import FlowPlayerAPI
import Foundation

/// User shaders (docs/architecture/modules.md#usershaders): mpv-style `.glsl` and Flow `.metal` files imported into the
/// module's storage, each a Display node type users add to `render.display-nodes` with its own `//!PARAM`s.
public final class UserShadersModule: FlowModule {
    public static let id = "dev.lanstar.flow.user-shaders"
    public static let name = "User Shaders"

    /// The id of the node type of the imported file `name`, what `render.display-nodes` entries name in `type`.
    public static func nodeType(ofFile name: String) -> String {
        "user-shader." + name
    }

    /// The parameters of the node type of the imported file `name`, parsed as `shader`: none if entries cannot hold its
    /// `//!PARAM`s (`NodeType.parameterProblem`).
    public static func parameters(of shader: UserShader, file name: String) -> [NodeParameter] {
        UserShaderType(name: name, parsed: .success(shader), compiler: LazyCompiler(cacheDirectory: nil)).parameters
    }

    private let compiler: LazyCompiler
    private var types: UserShaderTypes?

    public convenience init() {
        self.init(cacheDirectory: UserShaderCompiler.defaultCacheDirectory)
    }

    /// `cacheDirectory`: where compiled shaders are kept; `nil` keeps them in memory only.
    init(cacheDirectory: URL?) {
        compiler = LazyCompiler(cacheDirectory: cacheDirectory)
    }

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        // Benchmarks provide no storage: no shader runs there.
        let store = (try? context.storage).map(UserShaderStore.init)
        let types = UserShaderTypes(components: context.components, store: store, compiler: compiler)
        self.types = types
        types.load()
        var directory: (@MainActor () throws -> URL)?
        if let store { directory = { try store.storage.directory() } }
        do {
            // The Processing page's list of shaders: the only way to import one.
            try context.ui.register(ModuleFileList(
                fileExtensions: UserShaderStore.fileExtensions,
                files: { [weak self] in try self?.files() ?? [] },
                importFile: { [weak self] url in
                    guard let self else { throw UserShaderBuildError.notImported(url.lastPathComponent) }
                    return try importShader(from: url)
                },
                remove: { [weak self] name in try self?.remove(name) },
                directory: directory
            ))
        } catch .unavailable {
            // No frontend, e.g. Benchmarks.
        }
    }

    @MainActor
    public func deactivate() {
        types?.stop()
        types = nil
    }

    // MARK: Import, for the editor only: not a property or command, so MCP, the CLI, and `flow://` cannot reach it.

    /// Copies a `.glsl` or `.metal` file into the module's storage, replacing one of the same name, and registers its
    /// node type again; returns its name.
    @MainActor
    func importShader(from url: URL) throws -> String {
        guard let types else { throw UserShaderBuildError.notImported(url.lastPathComponent) }
        return try types.importShader(from: url)
    }

    /// The imported shaders' names, sorted.
    @MainActor
    func names() throws -> [String] {
        try types?.names() ?? []
    }

    @MainActor
    func remove(_ name: String) throws {
        try types?.remove(name)
    }

    /// The imported shaders, sorted, with their node types, `//!HOOK`s, and `//!PARAM`s; one that does not parse shows
    /// with neither, and statistics say why once it is listed, as does one until parsed, which `render.node-types`
    /// follows.
    @MainActor
    func files() throws -> [ModuleFileList.File] {
        guard let types else { return [] }
        return try types.names().map { name in
            let type = types.type(named: name)
            var hooks: [String] = []
            for hook in type?.shader?.passes.flatMap(\.hooks) ?? [] where !hooks.contains(hook) {
                hooks.append(hook)
            }
            return ModuleFileList.File(name: name, nodeType: Self.nodeType(ofFile: name), tags: hooks, parameters: type?.parameters ?? [])
        }
    }

    /// For tests: waits for the files to be parsed and their types registered.
    @MainActor
    func settle() async {
        await types?.settle()
    }
}
