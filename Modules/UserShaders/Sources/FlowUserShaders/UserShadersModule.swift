public import FlowModuleAPI
import FlowModuleUI
import FlowPlayerAPI
import Foundation

/// User shaders (docs/architecture/modules.md#usershaders): mpv-style `.glsl` and Flow `.metal` files imported into the
/// module's storage, run at their `//!HOOK`s in `render.user-shaders` order with `render.user-shader-opts`.
public final class UserShadersModule: FlowModule {
    public static let id = "dev.lanstar.flow.user-shaders"
    public static let name = "User Shaders"

    private let cacheDirectory: URL?
    private var store: UserShaderStore?
    private var nodes: UserShaderNodes?
    private var observers: [ObserverToken] = []
    /// `files()`'s entries by name, with the modification date they were parsed at: parsing reads `//!TEXTURE` data.
    private var describedFiles: [String: (modified: Date, file: ModuleFileList.File)] = [:]

    public convenience init() {
        self.init(cacheDirectory: UserShaderCompiler.defaultCacheDirectory)
    }

    /// `cacheDirectory`: where compiled shaders are kept; `nil` keeps them in memory only.
    init(cacheDirectory: URL?) {
        self.cacheDirectory = cacheDirectory
    }

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.vocabulary.register(PropertyDescriptor(
            .renderUserShaders,
            default: [],
            savable: true,
            summary: "Imported user shaders (.glsl, .metal) to run, by file name, in order; import them in the settings window.",
            normalize: { Self.validNames($0) },
            invalidParts: { names in names.indices.filter { !Self.validNames(names).contains(names[$0]) }.map { "[\($0)]" } }
        ))
        try context.vocabulary.register(PropertyDescriptor(
            .renderUserShaderOpts,
            default: PropertyObject(),
            savable: true,
            summary: "{parameter: value} for the //!PARAMs of user shaders: numbers, or an ENUM's name; one name sets every shader's.",
            normalize: { PropertyObject($0.members.filter { Self.isOptionValue($0.value) }) },
            invalidParts: { options in options.members.filter { !Self.isOptionValue($0.value) }.map(\.key) }
        ))
        // Benchmarks provide no storage: no shader runs there.
        let store = (try? context.storage).map(UserShaderStore.init)
        let nodes = UserShaderNodes(components: context.components, player: context.player, store: store, cacheDirectory: cacheDirectory)
        observers = [
            context.player.observe(.renderUserShaders) { _ in nodes.update() },
            context.player.observe(.renderUserShaderOpts) { _ in nodes.update() },
        ]
        self.store = store
        self.nodes = nodes
        nodes.update()
        var directory: (@MainActor () throws -> URL)?
        if let store { directory = { try store.storage.directory() } }
        do {
            // The Processing page's list of shaders: the only way to import one.
            try context.ui.register(ModuleFileList(
                property: PropertyKey<[String]>.renderUserShaders.name,
                fileExtensions: UserShaderStore.fileExtensions,
                files: { [weak self] in try self?.files() ?? [] },
                importFile: { [weak self] url in
                    guard let self else { throw UserShaderBuildError.notImported(url.lastPathComponent) }
                    return try importShader(from: url)
                },
                remove: { [weak self] name in try self?.remove(name) },
                problems: { [weak self] in self?.failures ?? [:] },
                directory: directory
            ))
        } catch .unavailable {
            // No frontend, e.g. Benchmarks.
        }
    }

    @MainActor
    public func deactivate() {
        nodes?.stop()
        nodes = nil
        store = nil
        observers = []
    }

    // MARK: Import, for the editor only: not a property or command, so MCP, the CLI, and `flow://` cannot reach it.

    /// Copies a `.glsl` or `.metal` file into the module's storage, replacing one of the same name; returns its name,
    /// what `render.user-shaders` lists.
    @MainActor
    func importShader(from url: URL) throws -> String {
        guard let store else { throw UserShaderBuildError.notImported(url.lastPathComponent) }
        let name = try store.importShader(from: url)
        nodes?.update(force: true)
        return name
    }

    /// The imported shaders' names, sorted.
    @MainActor
    func names() throws -> [String] {
        try store?.names() ?? []
    }

    @MainActor
    func remove(_ name: String) throws {
        try store?.remove(name)
        nodes?.update(force: true)
    }

    /// The imported shaders, sorted, with their `//!HOOK`s and `//!PARAM`s; one that no longer parses, e.g. changed
    /// on disk, shows with neither, and the build says why once it is listed. Parses only files written since the last
    /// call.
    @MainActor
    func files() throws -> [ModuleFileList.File] {
        guard let store else { return [] }
        let names = try store.names()
        describedFiles = describedFiles.filter { names.contains($0.key) }
        return names.map { name in
            let modified = store.modificationDate(of: name)
            if let modified, let described = describedFiles[name], described.modified == modified { return described.file }
            let file = Self.describe(name, store: store)
            if let modified { describedFiles[name] = (modified, file) }
            return file
        }
    }

    private static func describe(_ name: String, store: UserShaderStore) -> ModuleFileList.File {
        guard let shader = try? store.shader(named: name) else { return ModuleFileList.File(name: name) }
        var hooks: [String] = []
        for hook in shader.passes.flatMap(\.hooks) where !hooks.contains(hook) {
            hooks.append(hook)
        }
        return ModuleFileList.File(name: name, tags: hooks, parameters: parameters(of: shader))
    }

    /// `shader`'s `//!PARAM`s as the editor shows them.
    private static func parameters(of shader: UserShader) -> [NodeParameter] {
        shader.parameters.map(\.nodeParameter).map { parameter in
            let kind: NodeParameter.Kind = switch parameter.kind {
            case .number(let range, let isInteger): .number(range, isInteger: isInteger)
            case .choice(let choices): .choice(choices)
            }
            return NodeParameter(
                name: parameter.name,
                title: LocalizedStringResource(String.LocalizationValue(parameter.title)),
                kind: kind,
                defaultValue: parameter.defaultValue
            )
        }
    }

    /// Shaders the last build left out, by name, and why.
    @MainActor
    var failures: [String: String] {
        nodes?.failures ?? [:]
    }

    /// For tests: waits for the build in progress.
    @MainActor
    func settle() async {
        await nodes?.settle()
    }

    private static func validNames(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { UserShaderStore.isValidName($0) && seen.insert($0).inserted }
    }

    private static func isOptionValue(_ value: PropertyValue) -> Bool {
        switch value {
        case .int, .double, .string: true
        default: false
        }
    }
}
