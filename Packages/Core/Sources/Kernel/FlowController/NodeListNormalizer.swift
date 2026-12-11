import FlowPlayerAPI
import Synchronization

/// Normalizes `render.frame-nodes` and `render.display-nodes` by the types `render.node-types` lists, as the controller
/// last stored them. A class behind a lock because the properties' descriptors hold it in `@Sendable` closures.
final class NodeListNormalizer: Sendable {
    private let types = Mutex<[PlayerNodeType]>([])

    func update(_ types: [PlayerNodeType]) {
        self.types.withLock { $0 = types }
    }

    /// Each entry needs a non-empty string `type`; `bypass` is a Bool, `false` if missing; an entry of a listed type has
    /// its parameters normalized (`PlayerNodeType.normalize`), others stay as they are. `invalidParts` names what took a
    /// default because it was invalid, e.g. `[0].bypass`. `nil` if an entry has no `type`.
    func normalize(_ nodes: [PropertyObject]) -> (nodes: [PropertyObject], invalidParts: [String])? {
        let types = types.withLock { $0 }
        var normalized: [PropertyObject] = []
        var invalidParts: [String] = []
        for (index, var node) in nodes.enumerated() {
            guard case .string(let id) = node["type"], !id.isEmpty else { return nil }
            switch node["bypass"] {
            case .bool:
                break
            case nil:
                node["bypass"] = .bool(false)
            default:
                node["bypass"] = .bool(false)
                invalidParts.append("[\(index)].bypass")
            }
            if let type = types.first(where: { $0.id == id }) {
                let (entry, invalidKeys) = type.normalize(node)
                node = entry
                invalidParts += invalidKeys.map { "[\(index)].\($0)" }
            }
            normalized.append(node)
        }
        return (normalized, invalidParts)
    }
}
