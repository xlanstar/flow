import FlowModuleABI
import FlowPlayerAPI
import Foundation

/// One `SDK/conformance/scenarios/<name>.json`: steps on a fresh copy of the module, loaded by Flow's loader with Flow's
/// capabilities but `without`. Any module passes a general scenario; a `spec` one checks what `SDK/conformance/SPEC.md`
/// defines, its expectations naming what SPEC.md records. `{id}` in their strings is the module's manifest id.
struct Scenario: Decodable {
    var summary: String
    /// Of SPEC.md's example module rather than general.
    var spec: Bool?
    /// Skipped once the module is loaded if it does not use them all.
    var uses: [String]?
    /// Capabilities Flow leaves out of `FlowHost`.
    var without: [String]?
    /// Replaces the copy's manifest `id` and `requires`.
    var manifest: ManifestChange?
    var steps: [ScenarioStep]

    /// The `<name>.json` scenarios in `directory`, or SDK/conformance/scenarios as built in if `nil`, by name.
    static func all(in directory: URL? = nil) throws -> [(name: String, scenario: Scenario)] {
        let files = try directory.map { directory in
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).map { url in
                try (name: url.lastPathComponent, data: Data(contentsOf: url))
            }
        } ?? SDKFiles.conformanceScenarios.map { (name: $0.path, data: Data($0.contents.utf8)) }
        return try files.filter { $0.name.hasSuffix(".json") }.sorted { $0.name < $1.name }.map { file in
            do {
                return try (String(file.name.dropLast(".json".count)), JSONDecoder().decode(Scenario.self, from: file.data))
            } catch {
                throw ScenarioFailure("\(file.name): \(error)")
            }
        }
    }

    /// Whether it activates the module expecting no error: not worth running once activating failed.
    var activates: Bool {
        steps.contains { $0.do == .activate && $0.error == nil }
    }

    /// Whether it runs nodes on the GPU: a process's first GPU work, even a 4 KB blit, holds ~170 MB of Metal's driver
    /// memory, ~55 MB more with shader validation, so the runner runs one such scenario at a time.
    var runsOnGPU: Bool {
        steps.contains { [.render, .filter, .filterStream, .encode, .encodeFrameNodes].contains($0.do) }
    }

    struct ManifestChange: Decodable {
        var id: String?
        var requires: [String]?
    }

    /// A number, or the name of a `FLOW_OK` or `FLOW_ERROR_*` code.
    struct Code: Decodable, Equatable {
        static let names: [String: Int32] = [
            "FLOW_OK": FLOW_OK, "FLOW_ERROR_FAILED": FLOW_ERROR_FAILED, "FLOW_ERROR_RESET_REQUIRED": FLOW_ERROR_RESET_REQUIRED,
            "FLOW_ERROR_DUPLICATE": FLOW_ERROR_DUPLICATE, "FLOW_ERROR_REVOKED": FLOW_ERROR_REVOKED,
            "FLOW_ERROR_INCOMPATIBLE": FLOW_ERROR_INCOMPATIBLE,
        ]

        let value: Int64

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Int64.self) {
                self.value = value
                return
            }
            let name = try container.decode(String.self)
            guard let code = Self.names[name] else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "unknown code \(name)")
            }
            value = Int64(code)
        }
    }
}

/// An action, then checks of what Flow and the module recorded.
struct ScenarioStep: Decodable {
    enum Action: String, Decodable {
        /// Nothing: only the checks, e.g. those of one capability (`uses`).
        case check
        /// Activates a new `NativeModule` with a new registry.
        case activate
        case deactivate
        /// `flow_test_register_again()`, `flow_test_register_node_again()`.
        case registerAgain, registerNodeAgain
        /// Opens `url` through the module's media source and demuxer, and decodes every track with its decoders.
        case play
        /// Makes an entry of the node type `type` with `arguments`, normalized as Flow does, off the main thread; its
        /// nodes are those `render` and `update` take.
        case make
        /// Asks the type of the last `make` whether its nodes take `arguments` (normalized); `result` is 1 or 0.
        case update
        /// Configures, prepares, and encodes `node`, registered or of the last `make`, on a 4 × 4 texture of `input`.
        case render
        /// Runs the nodes of the last `make`, of a Frame Graph type, through Flow's Metal 4 segment on a 4 × 4 frame of
        /// its first node's first layout, whose samples are `input`.
        case filter
        /// As `filter`, on the frames `inputs` at 24 fps, expecting the frames `outputs`.
        case filterStream
        /// Configures every Metal 4 node, registered or made by each Display Graph node type with each of
        /// `choiceArguments`, at its hook for a 64 × 64 input scaled to 128 × 128, each binding of the input's spec, and
        /// prepares it, also when `configure` fails, by which a node leaves itself out of the plan; an output for which
        /// Flow would leave it out fails. An entry other than the defaults may fail to `make`: Flow leaves it out.
        case prepare
        /// Configures as `prepare`, node types with their defaults only, then prepares and encodes a frame of each node
        /// that has no bindings and does not leave itself out, through Flow's adapter: no GPU error, every pixel of the
        /// output written, and no allocation on the calling thread in a second encode in the same encoder.
        case encode
        /// Runs four frames of 64 × 64 at 24 fps through the nodes each Frame Graph type makes with its defaults, as
        /// `filter`, to the last output: one that interpolates encodes too.
        case encodeFrameNodes
        /// Deactivates and retires the module, lets go of everything Flow holds, and waits for `FlowModule.destroy`.
        case retire
    }

    var `do`: Action
    /// Skipped once the module is loaded if it does not use them all.
    var uses: [String]?
    var url: String?
    var node: String?
    /// `make`'s node type, after `{id}.`.
    var type: String?
    /// `make`'s and `update`'s values of the entry, by parameter name.
    var arguments: [String: ArgumentValue]?
    /// `make`: the ids of the nodes made, after `{id}.`.
    var nodes: [String]?
    /// RGBA of `render`'s input, and of every pixel it draws; for `filter`, Y′, Cb, and Cr of every sample, normalized as
    /// the layout stores them, and their mean in the output.
    var input: [Float]?
    var output: [Float]?
    /// `filterStream`: `input` of each frame, and every frame it outputs.
    var inputs: [[Float]]?
    var outputs: [OutputFrame]?
    /// The action fails with this description.
    var error: String?
    /// What `registerAgain` or `update` returns.
    var result: Scenario.Code?
    /// Whether the binary is loaded afterwards.
    var loaded: Bool?
    /// Ids (property names for `vocabulary.property`) registered, by capability, after `{id}.`; checked for capabilities
    /// the module uses.
    var registered: [String: [String]]?
    /// The registrations Flow refused so far, as `<id>: <reason>`.
    var refused: [String]?
    /// `activate`: the same ids as the activation before.
    var registersAsBefore: Bool?
    /// `play`: packets per track, frames pushed, PCM frames written (per channel), and subtitle events.
    var packets: [Int]?
    var frames: Int?
    var pcmFrames: Int?
    var events: Int?
    /// `retire`: whether `FlowModule.destroy` ran once Flow let go of everything.
    var destroyed: Bool?
    /// `flow_test_counter` and `flow_test_text`.
    var counters: [String: Scenario.Code]?
    var texts: [String: String]?
}

/// A frame `filterStream` expects.
struct OutputFrame: Decodable {
    /// Its time, in frames of the output's rate.
    var time: Int64
    /// As `ScenarioStep.output`.
    var values: [Float]
}

/// A JSON value of `ScenarioStep.arguments`: a boolean, number, or string.
struct ArgumentValue: Decodable {
    let value: PropertyValue

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            value = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            value = .int(int)
        } else if let double = try? container.decode(Double.self) {
            value = .double(double)
        } else {
            value = try .string(container.decode(String.self))
        }
    }
}
