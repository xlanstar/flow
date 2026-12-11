import FlowDiagnostics
import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Metal
import os
import Synchronization

private let log = FlowLog.logger(module: "FlowUserShaders")

/// The nodes of `render.user-shaders` (docs/architecture/modules.md#usershaders): rebuilt off the main actor when the
/// list or a `CONSTANT`／`DEFINE` parameter changes, then registered in place of the previous ones, so the picture keeps
/// the old shaders until the new ones compile. A shader that fails is left out whole, with its reason.
@MainActor
final class UserShaderNodes {
    /// What one build made: each shader's nodes in list order, and why the others were left out.
    struct Build: Sendable {
        /// `render.user-shader-opts` it compiled with.
        var options: PropertyObject
        var nodes: [UserShaderNode] = []
        /// Parsed, for the next `Key`.
        var shaders: [String: UserShader] = [:]
        var failures: [String: String] = [:]
    }

    /// What a build depends on: the list, and the compiled-in parameters of each shader.
    struct Key: Equatable {
        let names: [String]
        let values: [[String: Double]]
    }

    private let components: any ComponentRegistry
    private let player: any PlayerAPI
    private let store: UserShaderStore?
    private let compiler: LazyCompiler
    private var registered: [UserShaderNode] = []
    private var shaders: [String: UserShader] = [:]
    private var key: Key?
    private var generation = 0
    private var building: Task<Void, Never>?
    /// Shaders the last build left out, by name, and why.
    private(set) var failures: [String: String] = [:]

    init(components: any ComponentRegistry, player: any PlayerAPI, store: UserShaderStore?, cacheDirectory: URL?) {
        self.components = components
        self.player = player
        self.store = store
        compiler = LazyCompiler(cacheDirectory: cacheDirectory)
    }

    /// Builds again if the list or a compiled-in parameter changed, or always with `force` (an import replaced a file).
    func update(force: Bool = false) {
        let names = player.value(of: .renderUserShaders)
        let options = player.value(of: .renderUserShaderOpts)
        let key = Key(names: names, values: names.map { shaders[$0].map { Self.compiledValues($0, options: options) } ?? [:] })
        guard force || key != self.key else { return }
        self.key = key
        generation += 1
        let generation = generation
        let previous = building
        previous?.cancel()
        let store = store, compiler = compiler
        // One build at a time: each blocks a thread while glslang translates, and a superseded one stops at its next shader.
        building = Task { @concurrent [weak self] in
            await previous?.value
            guard !Task.isCancelled, let build = await Self.build(names, options: options, store: store, compiler: compiler) else {
                return
            }
            await self?.apply(build, generation: generation)
        }
    }

    /// Builds nothing more; the host's revocation removes the registered nodes.
    func stop() {
        generation += 1
        building?.cancel()
        building = nil
    }

    /// Waits until no build is in progress, including the ones a finished build starts, for tests.
    func settle() async {
        while let task = building {
            await task.value
            if building == task { break }
        }
    }

    private func apply(_ build: Build, generation: Int) {
        guard generation == self.generation else { return }
        building = nil
        shaders = build.shaders
        failures = build.failures
        // What it compiled, so `update` sees options changed meanwhile for shaders not parsed when it started.
        let names = key?.names ?? []
        key = Key(names: names, values: names.map { build.shaders[$0].map { Self.compiledValues($0, options: build.options) } ?? [:] })
        do {
            for node in registered {
                try components.unregister(node)
            }
            registered = []
            try register(build.nodes)
        } catch {
            // Revoked: the module stopped meanwhile.
            registered = []
        }
        for (name, reason) in failures.sorted(by: { $0.key < $1.key }) {
            log.publish(.error, "user shader \(name) left out: \(reason)")
        }
        update()
    }

    /// Registers `nodes`, leaving out whole a shader with a node id another node holds.
    private func register(_ nodes: [UserShaderNode]) throws(RegistrationError) {
        for node in nodes {
            guard let name = node.descriptor.userShader, failures[name] == nil else { continue }
            do {
                try components.register(node)
                registered.append(node)
            } catch .duplicate(let id) {
                failures[name] = "node \(id) is already registered"
                for added in registered where added.descriptor.userShader == name {
                    try components.unregister(added)
                }
                registered.removeAll { $0.descriptor.userShader == name }
            }
        }
    }

    /// Off the main actor: parses, translates, and compiles every pass of `names`, each shader at its place.
    private nonisolated static func build(
        _ names: [String],
        options: PropertyObject,
        store: UserShaderStore?,
        compiler: LazyCompiler
    ) async -> Build? {
        var build = Build(options: options)
        for (order, name) in names.enumerated() where build.shaders[name] == nil && build.failures[name] == nil {
            guard !Task.isCancelled else { return nil }
            do {
                guard let store else { throw UserShaderBuildError.notImported(name) }
                let shader = try store.shader(named: name)
                build.shaders[name] = shader
                build.nodes += try await nodes(of: shader, named: name, order: order, options: options, compiler: compiler.get())
            } catch {
                build.failures[name] = "\(error)"
            }
        }
        guard !Task.isCancelled else { return nil }
        if let compiler = try? compiler.get() { compiler.keepStates(of: build.nodes.map(\.program)) }
        return build
    }

    nonisolated static func nodes(
        of shader: UserShader,
        named name: String,
        order: Int,
        options: PropertyObject,
        compiler: UserShaderCompiler
    ) async throws -> [UserShaderNode] {
        if let major = shader.flowMajorVersion, ![Metal4ShaderABI.major, Metal4ShaderABI.major - 1].contains(major) {
            throw UserShaderBuildError.unsupportedFlowVersion(major)
        }
        var values: [String: Double] = [:]
        for parameter in shader.parameters {
            values[parameter.name] = parameter.value(options[parameter.name])
        }
        var places: [(pass: Int, context: UserShaderPassContext)] = []
        for (index, pass) in shader.passes.enumerated() {
            // A repeated HOOK would make a second node of the same id, which the host rejects.
            for (offset, stage) in pass.hooks.enumerated() where !pass.hooks[..<offset].contains(stage) {
                // A hook Flow lacks never fires, as mpv's for a texture the source lacks.
                guard UserShaderStage.hook(stage) != nil else {
                    log.publish(.info, "user shader \(name) hooks \(stage), which never fires")
                    continue
                }
                places.append((index, UserShaderPassContext(shader: shader, pass: pass, stage: stage, parameterValues: values)))
            }
        }
        let programs = try places.map { try compiler.program($0.context) }
        // A superseded build returns nil before it applies; skip the compile.
        guard !Task.isCancelled else { return [] }
        let states = try await compiler.pipelineStates(programs)
        let resources = try UserShaderResources(shader, device: compiler.device)
        let compiled = compiledValues(shader, options: options)
        return try zip(places, zip(programs, states)).map { place, compiledPass in
            try UserShaderNode(
                id: "\(name)#\(place.pass)@\(place.context.stage)",
                userOrder: order,
                userShader: name,
                shader: shader,
                pass: shader.passes[place.pass],
                stage: place.context.stage,
                compiledValues: compiled,
                program: compiledPass.0,
                state: compiledPass.1,
                resources: resources
            )
        }
    }

    /// Values of `shader`'s `CONSTANT` and `DEFINE` parameters, which a change recompiles.
    nonisolated static func compiledValues(_ shader: UserShader, options: PropertyObject) -> [String: Double] {
        var values: [String: Double] = [:]
        for parameter in shader.parameters where parameter.mode == .constant || parameter.mode == .define {
            values[parameter.name] = parameter.value(options[parameter.name])
        }
        return values
    }
}

/// The compiler, made on the first build, so activating the module compiles nothing.
final class LazyCompiler: Sendable {
    private let cacheDirectory: URL?
    private let compiler = Mutex<UserShaderCompiler?>(nil)

    init(cacheDirectory: URL?) {
        self.cacheDirectory = cacheDirectory
    }

    func get() throws(UserShaderBuildError) -> UserShaderCompiler {
        try compiler.withLock { compiler throws(UserShaderBuildError) in
            if let compiler { return compiler }
            guard let device = MTLCreateSystemDefaultDevice() else { throw .noDevice }
            let made = try UserShaderCompiler(device: device, cacheDirectory: cacheDirectory)
            compiler = made
            return made
        }
    }
}
