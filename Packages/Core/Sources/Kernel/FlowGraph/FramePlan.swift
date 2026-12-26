public import FlowModuleAPI
public import FlowPlayerAPI

/// The Frame Graph compiled from `render.frame-nodes`: the kept nodes in the user's order, consecutive nodes of one
/// runtime in one segment, and the entries left out with why. Equal plans run the same, so the engine recompiles on a
/// change of the list, the node types, or the runtimes, and rebuilds the segments only when the plan differs.
public struct FramePlan: Sendable, Equatable {
    /// A node and the entry it was made from.
    public struct Node: Sendable, Equatable {
        public var node: any RenderNode
        /// Its entry's index in `render.frame-nodes`.
        public var entry: Int
        /// What `NodeType.make` got.
        public var arguments: [String: PropertyValue]

        public init(node: any RenderNode, entry: Int, arguments: [String: PropertyValue]) {
            self.node = node
            self.entry = entry
            self.arguments = arguments
        }

        /// By what made it, not by instance: each compile makes new nodes.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry == rhs.entry && lhs.arguments == rhs.arguments && lhs.node.descriptor == rhs.node.descriptor
        }
    }

    /// Consecutive nodes of one runtime, which `runtime.makeSegment` makes into one `FrameSource`.
    public struct Segment: Sendable, Equatable {
        public var runtime: any FrameRuntime
        /// In the user's order.
        public var nodes: [Node]
        /// `runtime.requirements(for:)` of the nodes.
        public var requirements: SegmentRequirements

        public init(runtime: any FrameRuntime, nodes: [Node], requirements: SegmentRequirements) {
            self.runtime = runtime
            self.nodes = nodes
            self.requirements = requirements
        }

        /// For `FrameRuntime.makeSegment`.
        public var renderNodes: [any RenderNode] { nodes.map(\.node) }

        /// Indices of the entries its nodes come from, in order, once each.
        public var entries: [Int] {
            var entries: [Int] = []
            for node in nodes where entries.last != node.entry {
                entries.append(node.entry)
            }
            return entries
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.runtime === rhs.runtime && lhs.nodes == rhs.nodes && lhs.requirements == rhs.requirements
        }
    }

    /// An entry, or one of its nodes, left out of the plan.
    public struct Skip: Sendable, Hashable, CustomStringConvertible {
        /// Index in `render.frame-nodes`.
        public var entry: Int
        /// Short English phrase for the list and logs.
        public var reason: String

        public init(entry: Int, reason: String) {
            self.entry = entry
            self.reason = reason
        }

        public var description: String { "[\(entry)]: \(reason)" }
    }

    /// First to last; empty without a Frame Graph.
    public var segments: [Segment]
    /// In entry order.
    public var skipped: [Skip]

    public init(segments: [Segment] = [], skipped: [Skip] = []) {
        self.segments = segments
        self.skipped = skipped
    }

    /// Compiles normalized `render.frame-nodes` entries with the registered `types` and `runtimes`. Leaves out an entry
    /// in `excluded` (with its reason, e.g. a segment that failed: removing it lets its neighbors merge), bypassed, of a
    /// type not registered or of the Display Graph, or whose `make` throws; and a node not placed `.frame` or whose runtime is not in `runtimes`.
    /// `make` gets the entry's value of each of the type's parameters.
    public static func compile(
        _ entries: [PropertyObject],
        types: [any NodeType],
        runtimes: [any FrameRuntime],
        excluded: [Int: String] = [:]
    ) -> FramePlan {
        var plan = FramePlan()
        var kept: [(runtime: any FrameRuntime, node: Node)] = []
        for (index, entry) in entries.enumerated() {
            let made: (nodes: [any RenderNode], arguments: [String: PropertyValue])
            do throws(EntrySkipped) {
                if let reason = excluded[index] { throw EntrySkipped(reason: reason) }
                made = try make(entry, types: types)
            } catch {
                plan.skipped.append(Skip(entry: index, reason: error.reason))
                continue
            }
            for node in made.nodes {
                let id = node.descriptor.id
                if node.descriptor.placement != .frame {
                    plan.skipped.append(Skip(entry: index, reason: "\(id) is placed in the Display Graph"))
                } else if let runtime = runtimes.first(where: { $0.id == node.runtime }) {
                    kept.append((runtime, Node(node: node, entry: index, arguments: made.arguments)))
                } else {
                    plan.skipped.append(Skip(entry: index, reason: "\(id) runs on \(node.runtime), not a Frame Graph runtime"))
                }
            }
        }
        var start = kept.startIndex
        while start < kept.endIndex {
            let runtime = kept[start].runtime
            let end = kept[start...].firstIndex { $0.runtime !== runtime } ?? kept.endIndex
            let nodes = kept[start..<end].map(\.node)
            plan.segments.append(Segment(runtime: runtime, nodes: nodes, requirements: runtime.requirements(for: nodes.map(\.node))))
            start = end
        }
        return plan
    }

    private struct EntrySkipped: Error {
        var reason: String
    }

    /// The nodes of a kept entry, from its value of each of its type's parameters.
    private static func make(
        _ entry: PropertyObject,
        types: [any NodeType]
    ) throws(EntrySkipped) -> (nodes: [any RenderNode], arguments: [String: PropertyValue]) {
        if entry["bypass"] == .bool(true) { throw EntrySkipped(reason: PlayerStatistics.NodeStatus.bypassedByUser) }
        guard case .string(let id) = entry["type"] else { throw EntrySkipped(reason: "no type") }
        guard let type = types.first(where: { $0.id == id }) else { throw EntrySkipped(reason: "no node type \(id)") }
        guard type.graph == .frame else { throw EntrySkipped(reason: "display node type in the Frame list") }
        var arguments: [String: PropertyValue] = [:]
        for parameter in type.parameters {
            arguments[parameter.name] = entry[parameter.name] ?? parameter.defaultValue
        }
        let nodes: [any RenderNode]
        do {
            nodes = try type.make(arguments)
        } catch {
            throw EntrySkipped(reason: String(describing: error))
        }
        guard !nodes.isEmpty else { throw EntrySkipped(reason: "\(id) made no nodes") }
        return (nodes, arguments)
    }
}

// MARK: Format negotiation

extension FramePlan {
    /// What the decoder may output: the layouts the first segment takes, or without segments `display` (the
    /// `DisplayRuntime.acceptedPixelFormats`). A decoder already running with another output is replaced.
    public func decoderFormats(display: Set<VideoPixelFormat>) -> Set<VideoPixelFormat> {
        segments.first.map { Set($0.requirements.pixelFormats) } ?? display
    }

    /// What segment `index` must output: the layouts the next segment takes, or the last one's `display`.
    public func outputFormats(ofSegment index: Int, display: Set<VideoPixelFormat>) -> Set<VideoPixelFormat> {
        index + 1 < segments.count ? Set(segments[index + 1].requirements.pixelFormats) : display
    }

    /// After `makeSegment`, segment by segment from the first, since a segment's spec is known only once made: `nil` if
    /// `output` (its `spec.pixelFormat`) fits what follows, otherwise why to skip it. A skipped segment's entries go in
    /// `excluded` and the plan compiles again, so the budget and the neighbors follow.
    public func outputProblem(ofSegment index: Int, output: VideoPixelFormat, display: Set<VideoPixelFormat>) -> String? {
        guard !outputFormats(ofSegment: index, display: display).contains(output) else { return nil }
        let next = index + 1 < segments.count ? "\(segments[index + 1].runtime.id)" : "the display"
        return "outputs \(output), which \(next) does not take"
    }
}
