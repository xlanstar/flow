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
    /// The files being parsed off the main actor.
    private var parsing: Set<String> = []
    /// The parses running, by number, for `settle()`.
    private var parses: [Int: Task<Void, Never>] = [:]
    private var parseCount = 0

    init(components: any ComponentRegistry, store: UserShaderStore?, compiler: LazyCompiler) {
        self.components = components
        self.store = store
        self.compiler = compiler
    }

    /// Parses every imported file off the main actor, e.g. its `//!TEXTURE` data, then registers their types.
    func load() {
        _ = try? names()
    }

    /// Registers nothing more; the host's revocation removes the registered types.
    func stop() {
        parsing = []
        registered = [:]
    }

    /// Waits for the parses, for tests.
    func settle() async {
        // Each removes itself once its types are registered, maybe after starting another.
        while let parse = parses.values.first {
            await parse.value
        }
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
    /// it was parsed, e.g. in the Finder, is parsed again off the main actor, and the type of one gone is removed.
    func names() throws -> [String] {
        guard let store else { return [] }
        let names = try store.names()
        for name in registered.keys where !names.contains(name) {
            unregister(name)
        }
        let changed = names.filter { name in
            guard !parsing.contains(name) else { return false }
            guard let current = registered[name] else { return true }
            return current.modified != store.modificationDate(of: name)
        }
        if !changed.isEmpty { parse(changed) }
        return names
    }

    /// The type registered for `name`.
    func type(named name: String) -> UserShaderType? {
        registered[name]?.type
    }

    private func parse(_ names: [String]) {
        guard let store else { return }
        parsing.formUnion(names)
        parseCount += 1
        let number = parseCount
        let compiler = compiler
        parses[number] = Task { @concurrent [weak self] in
            let parsed = names.map { name in
                (
                    modified: store.modificationDate(of: name),
                    type: UserShaderType(name: name, parsed: Result { try store.shader(named: name) }, compiler: compiler)
                )
            }
            await self?.registerParsed(parsed, parse: number)
        }
    }

    private func registerParsed(_ parsed: [(modified: Date?, type: UserShaderType)], parse number: Int) {
        parses[number] = nil
        var isStale = false
        // A file `stop()` dropped is not registered.
        for (modified, type) in parsed where parsing.remove(type.name) != nil {
            // Written again meanwhile, or imported, which registered it.
            guard store?.modificationDate(of: type.name) == modified else {
                isStale = true
                continue
            }
            if let current = registered[type.name], current.modified == modified { continue }
            register(type, modified: modified)
        }
        if isStale { _ = try? names() }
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
