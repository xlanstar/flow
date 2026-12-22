import FlowExternal
import FlowMedia
import FlowMetal
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Metal

/// The steps on every node a module registers or its node types make, and those on one node type.
extension ScenarioSession {
    func prepareNodes() async throws {
        let nodes = Self.metal4Nodes(registrar?.renderNodes ?? [])
        let types = (registrar?.nodeTypes ?? []).filter { $0.graph == .display }
        guard !nodes.isEmpty || !types.isEmpty else { return }
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw SkippedStep(reason: "no Metal 4 GPU") }
        try Self.prepare(nodes, arguments: [:], device: device)
        for type in types {
            for arguments in choiceArguments(of: type.parameters) {
                do {
                    let entry = Self.normalize(arguments, of: type)
                    try await Self.prepare(Self.metal4Nodes(Self.make(type, entry)), arguments: entry, device: device)
                } catch NativeModuleError.failed where !arguments.isEmpty {
                    // Flow leaves the entry out too, e.g. for choices that do not go together.
                } catch {
                    let choices = arguments.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.jsonObject)" }
                    throw ScenarioFailure("\(type.id)\(choices.isEmpty ? "" : " with \(choices.joined(separator: ", "))"): \(error)")
                }
            }
        }
    }

    /// `nodes` of an entry of `arguments`; also a node that leaves itself out here, as it is in plans of other sizes: its
    /// shaders are checked all the same.
    private static func prepare(_ nodes: [any ShaderNode], arguments: [String: PropertyValue], device: any MTLDevice) throws {
        for node in nodes {
            guard case .display(let hook) = node.descriptor.placement else { continue }
            do {
                _ = try NodePassRunner.configure(node, hook: hook, arguments: arguments)
                if let sampler = node as? any Metal4SamplerNode { _ = try sampler.prepare(device: device) }
                try (node as? any Metal4ShaderNode)?.prepare(device: device)
            } catch {
                throw ScenarioFailure("\(node.descriptor.id): \(error)")
            }
        }
    }

    func encodeNodes() async throws {
        let nodes = try await allNodes()
        guard !nodes.isEmpty else { return }
        let runner: NodePassRunner
        do {
            runner = try NodePassRunner()
        } catch {
            throw SkippedStep(reason: "no Metal 4 GPU")
        }
        // Metal's debug layer allocates in every call.
        let countsAllocations = !["MTL_DEBUG_LAYER", "MTL_SHADER_VALIDATION"].contains { ProcessInfo.processInfo.environment[$0] == "1" }
        // Flow binds a node's bindings, which this pass cannot make.
        for (node, arguments) in nodes where node.descriptor.bindings.isEmpty {
            guard case .display(let hook) = node.descriptor.placement else { continue }
            do {
                try runner.encodeFrame(node, hook: hook, arguments: arguments, countsAllocations: countsAllocations)
            } catch {
                throw ScenarioFailure("\(node.descriptor.id): \(error)")
            }
        }
    }

    func encodeFrameNodes() async throws {
        for type in registrar?.nodeTypes ?? [] where type.graph == .frame {
            do {
                _ = try await FrameSegmentRunner.run(Self.make(type, Self.normalize([:], of: type)), input: [0.5, 0.5, 0.5])
            } catch NodePassRunner.RunnerError.noMetal4 {
                throw SkippedStep(reason: "no Metal 4 GPU")
            } catch {
                throw ScenarioFailure("\(type.id): \(error)")
            }
        }
    }

    // MARK: Node types

    func make(_ step: ScenarioStep) async throws {
        guard let name = step.type else { throw ScenarioFailure("make needs a type") }
        guard let type = registrar?.nodeTypes.first(where: { $0.id == "\(id).\(name)" }) else {
            throw ScenarioFailure("no node type \(id).\(name) registered")
        }
        let arguments = Self.normalize(step.arguments?.mapValues(\.value) ?? [:], of: type)
        let nodes = try await Self.make(type, arguments)
        made = NodeEntry(type: type, nodes: nodes, arguments: arguments)
        if let expected = step.nodes?.map({ "\(id).\($0)" }), nodes.map(\.descriptor.id) != expected {
            throw ScenarioFailure("made \(nodes.map(\.descriptor.id)), expected \(expected)")
        }
    }

    /// An entry of `type` with normalized `arguments`, made off the main actor as Flow makes it.
    private static func make(_ type: any NodeType, _ arguments: [String: PropertyValue]) async throws -> [any RenderNode] {
        try await Task.detached { try type.make(arguments) }.value
    }

    /// As Flow does before an entry's `make` and `update`.
    private static func normalize(_ arguments: [String: PropertyValue], of type: any NodeType) -> [String: PropertyValue] {
        Dictionary(uniqueKeysWithValues: type.parameters.map { parameter in
            (parameter.name, arguments[parameter.name].flatMap(parameter.normalize) ?? parameter.defaultValue)
        })
    }

    func update(_ step: ScenarioStep) throws {
        guard let made else { throw ScenarioFailure("update needs a make before") }
        let arguments = Self.normalize(step.arguments?.mapValues(\.value) ?? [:], of: made.type)
        let updated = made.type.update(made.nodes, with: arguments)
        if updated { self.made?.arguments = arguments }
        if let expected = step.result, expected.value != (updated ? 1 : 0) {
            throw ScenarioFailure("update returned \(updated), expected \(expected.value)")
        }
    }

    func filter(_ step: ScenarioStep) async throws {
        guard let made, made.type.graph == .frame else { throw ScenarioFailure("filter needs a make of a Frame Graph type before") }
        guard let input = step.input else { throw ScenarioFailure("filter needs an input") }
        let output: [Float]
        do {
            output = try await FrameSegmentRunner.run(made.nodes, input: input).values
        } catch NodePassRunner.RunnerError.noMetal4 {
            throw SkippedStep(reason: "no Metal 4 GPU")
        }
        guard let expected = step.output else { return }
        if output.count != expected.count || zip(output, expected).contains(where: { abs($0 - $1) > 2.0 / 255 }) {
            throw ScenarioFailure("output \(output), expected \(expected)")
        }
    }

    /// The registered Metal 4 nodes and samplers, then those each node type makes with its defaults, each with the
    /// arguments of its entry.
    func allNodes() async throws -> [(node: any ShaderNode, arguments: [String: PropertyValue])] {
        var nodes = Self.metal4Nodes(registrar?.renderNodes ?? []).map { (node: $0, arguments: [String: PropertyValue]()) }
        for type in registrar?.nodeTypes ?? [] {
            let arguments = Self.normalize([:], of: type)
            do {
                nodes += try await Self.metal4Nodes(Self.make(type, arguments)).map { ($0, arguments) }
            } catch {
                throw ScenarioFailure("\(type.id): \(error)")
            }
        }
        return nodes
    }

    static func metal4Nodes(_ nodes: [any RenderNode]) -> [any ShaderNode] {
        nodes.compactMap { node in
            node is any Metal4ShaderNode || node is any Metal4SamplerNode ? node as? any ShaderNode : nil
        }
    }
}

/// Arguments that make every node a type with `parameters` chooses between: the defaults (empty), then every other
/// combination of its choices and booleans; over `limit`, each value once with the others' defaults instead.
func choiceArguments(of parameters: [NodeParameter], limit: Int = 64) -> [[String: PropertyValue]] {
    var combinations: [[String: PropertyValue]] = [[:]]
    var alone = combinations
    for parameter in parameters {
        let values: [PropertyValue] = switch parameter.kind {
        case .choice(let choices): choices.map { .string($0) }
        case .bool: [.bool(false), .bool(true)]
        case .number, .file: []
        }
        let others = values.filter { $0 != parameter.defaultValue }
        alone += others.map { [parameter.name: $0] }
        combinations += others.flatMap { value in combinations.map { $0.merging([parameter.name: value]) { $1 } } }
        // Before the next parameter multiplies them again.
        if combinations.count > limit { combinations = Array(combinations.prefix(limit + 1)) }
    }
    return combinations.count > limit ? alone : combinations
}
