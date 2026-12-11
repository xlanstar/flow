import FlowDiagnostics
import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Metal
import os
import Synchronization

private let log = FlowLog.logger(module: "FlowUserShaders")

/// An imported shader as a Display node type (docs/architecture/modules.md#usershaders): `user-shader.<file name>`, its
/// `//!PARAM`s the parameters; each instance of `render.display-nodes` compiles its own nodes. A file that does not parse,
/// or whose `//!PARAM`s entries cannot hold, takes no parameters and fails `make` with why, so statistics list it.
struct UserShaderType: NodeType {
    /// The file's name.
    let name: String
    /// `nil` for a file it cannot run.
    let shader: UserShader?
    /// Why `make` fails; `nil` with `shader`.
    let problem: String?
    let parameters: [NodeParameter]
    private let compiler: LazyCompiler

    /// `parsed`: the file's shader, or why it does not parse.
    init(name: String, parsed: Result<UserShader, any Error>, compiler: LazyCompiler) {
        switch parsed {
        case .success(let shader):
            let usable = Self(name: name, shader: shader, problem: nil, parameters: Self.parameters(of: shader), compiler: compiler)
            if let problem = usable.parameterProblem {
                self.init(name: name, shader: nil, problem: problem, parameters: [], compiler: compiler)
            } else {
                self = usable
            }
        case .failure(let error):
            self.init(name: name, shader: nil, problem: String(describing: error), parameters: [], compiler: compiler)
        }
    }

    private init(name: String, shader: UserShader?, problem: String?, parameters: [NodeParameter], compiler: LazyCompiler) {
        self.name = name
        self.shader = shader
        self.problem = problem
        self.parameters = parameters
        self.compiler = compiler
    }

    var id: String { UserShadersModule.nodeType(ofFile: name) }
    // File names are not translated.
    var title: LocalizedStringResource { LocalizedStringResource(String.LocalizationValue(name)) }
    /// `Metal4ShaderNode.runtime`.
    var runtime: RuntimeID { RuntimeID("metal4") }
    var graph: NodeGraph { .display }

    /// Compiles every pass at every hook, blocking: the core makes instances off the main actor.
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        guard let shader else { throw UserShaderBuildError.unusable(problem ?? name) }
        return try Self.nodes(of: shader, named: name, arguments: arguments, compiler: compiler.get())
    }

    /// The nodes take uniform parameters in `configure`; a `CONSTANT` or `DEFINE` one is compiled in.
    @MainActor
    func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        guard let shader, let node = nodes.first as? UserShaderNode else { return false }
        return node.compiledValues == Self.compiledValues(shader, arguments: arguments)
    }

    /// `shader`'s `//!PARAM`s as node parameters.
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

    static func nodes(
        of shader: UserShader,
        named name: String,
        arguments: [String: PropertyValue],
        compiler: UserShaderCompiler
    ) throws -> [UserShaderNode] {
        if let major = shader.flowMajorVersion, ![Metal4ShaderABI.major, Metal4ShaderABI.major - 1].contains(major) {
            throw UserShaderBuildError.unsupportedFlowVersion(major)
        }
        var values: [String: Double] = [:]
        for parameter in shader.parameters {
            values[parameter.name] = parameter.value(arguments[parameter.name])
        }
        var places: [(pass: Int, context: UserShaderPassContext)] = []
        for (index, pass) in shader.passes.enumerated() {
            // mpv runs a pass at a repeated HOOK twice; once is what the shader means.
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
        let states = try compiler.pipelineStates(programs)
        let resources = try UserShaderResources(shader, device: compiler.device)
        let compiled = compiledValues(shader, arguments: arguments)
        return try zip(places, zip(programs, states)).map { place, compiledPass in
            try UserShaderNode(
                id: "\(name)#\(place.pass)@\(place.context.stage)",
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
    static func compiledValues(_ shader: UserShader, arguments: [String: PropertyValue]) -> [String: Double] {
        var values: [String: Double] = [:]
        for parameter in shader.parameters where parameter.mode == .constant || parameter.mode == .define {
            values[parameter.name] = parameter.value(arguments[parameter.name])
        }
        return values
    }
}

/// The compiler, made on the first `make`, so activating the module compiles nothing.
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
