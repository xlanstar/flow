import FlowDiagnostics
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os

private let log = FlowLog.logger(module: "FlowUserShaders")

/// The node types of the imported shaders (docs/architecture/modules.md#usershaders), one per file: parsed off the main
/// actor once the module starts, then again for a file imported, or written since it was parsed when the editor lists
/// them. Each parse registers the file's type anew, so the instances of a file written again are made again.
@MainActor
final class UserShaderTypes {
    private let components: any ComponentRegistry
    let store: UserShaderStore?
    private let compiler: LazyCompiler
    /// By file name, with the modification date it was parsed at.
    private var registered: [String: (modified: Date?, type: UserShaderType)] = [:]
    private var loading: Task<Void, Never>?

    init(components: any ComponentRegistry, store: UserShaderStore?, compiler: LazyCompiler) {
        self.components = components
        self.store = store
        self.compiler = compiler
    }

    /// Parses every imported file off the main actor, e.g. its `//!TEXTURE` data, then registers their types.
    func load() {
        guard let store else { return }
        let compiler = compiler
        loading = Task { @concurrent [weak self] in
            var parsed: [(modified: Date?, type: UserShaderType)] = []
            for name in (try? store.names()) ?? [] {
                let modified = store.modificationDate(of: name)
                parsed.append((modified, UserShaderType(name: name, parsed: Result { try store.shader(named: name) }, compiler: compiler)))
            }
            await self?.registerLoaded(parsed)
        }
    }

    /// Registers nothing more; the host's revocation removes the registered types.
    func stop() {
        loading?.cancel()
        loading = nil
        registered = [:]
    }

    /// Waits for `load()`, for tests.
    func settle() async {
        await loading?.value
    }

    /// Copies a `.glsl` or `.metal` file in, replacing one of the same name, and registers its type; returns its name.
    func importShader(from url: URL) throws -> String {
        guard let store else { throw UserShaderBuildError.notImported(url.lastPathComponent) }
        let (name, shader) = try store.importShader(from: url)
        register(UserShaderType(name: name, parsed: .success(shader), compiler: compiler), modified: store.modificationDate(of: name))
        return name
    }

    func remove(_ name: String) throws {
        try store?.remove(name)
        unregister(name)
    }

    /// The imported files' names, sorted, with the registered types brought up to date: a file written or added since
    /// it was parsed, e.g. in the Finder, is parsed again, and the type of one gone is removed.
    func names() throws -> [String] {
        guard let store else { return [] }
        let names = try store.names()
        for name in registered.keys where !names.contains(name) {
            unregister(name)
        }
        for name in names {
            let modified = store.modificationDate(of: name)
            if let current = registered[name], current.modified == modified { continue }
            register(UserShaderType(name: name, parsed: Result { try store.shader(named: name) }, compiler: compiler), modified: modified)
        }
        return names
    }

    /// The type registered for `name`.
    func type(named name: String) -> UserShaderType? {
        registered[name]?.type
    }

    private func registerLoaded(_ parsed: [(modified: Date?, type: UserShaderType)]) {
        guard loading != nil else { return }
        loading = nil
        for (modified, type) in parsed where registered[type.name] == nil && store?.modificationDate(of: type.name) == modified {
            register(type, modified: modified)
        }
        // Files changed meanwhile.
        _ = try? names()
    }

    private func register(_ type: UserShaderType, modified: Date?) {
        unregister(type.name)
        if let problem = type.problem { log.publish(.error, "user shader \(type.name) cannot run: \(problem)") }
        do {
            try components.register(type)
        } catch .revoked {
            // The module stopped.
            return
        } catch {
            log.publish(.error, "user shader \(type.name) left out: \(error)")
        }
        // Kept even if another module holds the id, so it is not parsed again until written again.
        registered[type.name] = (modified, type)
    }

    private func unregister(_ name: String) {
        guard let type = registered.removeValue(forKey: name)?.type else { return }
        try? components.unregister(type)
    }
}
