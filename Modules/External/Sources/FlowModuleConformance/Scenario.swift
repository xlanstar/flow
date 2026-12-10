import FlowModuleABI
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

    /// This checkout's scenarios: the default where `--scenarios` is not given.
    static let checkout = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../SDK/conformance/scenarios", directoryHint: .isDirectory).standardizedFileURL

    /// The `<name>.json` scenarios in `directory`, by name.
    static func all(in directory: URL) throws -> [(name: String, scenario: Scenario)] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                do {
                    return try (url.deletingPathExtension().lastPathComponent, JSONDecoder().decode(Scenario.self, from: Data(contentsOf: url)))
                } catch {
                    throw ScenarioFailure("\(url.lastPathComponent): \(error)")
                }
            }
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
        /// Configures, prepares, and encodes `node` on a 4 × 4 texture of `input`.
        case render
        /// Configures every Metal 4 node at its hook for a 64 × 64 input scaled to 128 × 128, and prepares it.
        case prepare
        /// Deactivates and retires the module, lets go of everything Flow holds, and waits for `FlowModule.destroy`.
        case retire
    }

    var `do`: Action
    /// Skipped once the module is loaded if it does not use them all.
    var uses: [String]?
    var url: String?
    var node: String?
    /// RGBA of `render`'s input, and of every pixel it draws.
    var input: [Float]?
    var output: [Float]?
    /// The action fails with this description.
    var error: String?
    /// What `registerAgain` returns.
    var result: Scenario.Code?
    /// Whether the binary is loaded afterwards.
    var loaded: Bool?
    /// Ids registered, by capability, after `{id}.`; checked for capabilities the module uses.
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
