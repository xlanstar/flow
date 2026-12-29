import FlowComponents
import FlowDiagnostics
import FlowGraph
import FlowModuleAPI
import FlowPlayerAPI
import os
import Synchronization

/// The instances of `render.display-nodes` (docs/architecture/rendering.md#node-types-and-parameters): makes each entry's nodes with
/// its `NodeType` off the main actor, reusing those of the last build where it can, and hands them over once all are
/// made. Apart from any media, so a load finds them made. Control plane.
@MainActor
final class DisplayNodeInstances {
    /// The nodes of the entries that made them, in list order; a bypassed entry's too, which plans leave out.
    private(set) var nodes: [DisplayNodes.Node] = []
    /// The entries left out before they made nodes, for `PlayerStatistics.nodes`.
    private(set) var statuses: [PlayerStatistics.NodeStatus] = []
    /// After a build changed `nodes` or `statuses`.
    var onChange: (@MainActor () -> Void)?

    /// An entry's nodes.
    private struct Made {
        var instance: DisplayNodes.Instance
        /// `Registration.number` of its type: registered again, it makes them again.
        var registration: Int
        var nodes: [any RenderNode]
    }

    /// An entry of a build.
    private enum Slot {
        case made(Made)
        /// Made off the main actor by `type`.
        case make(Made, type: any NodeType)
        /// Left out before it made nodes: its `type`, and why.
        case skipped(type: String, reason: String)
    }

    /// What a build reads.
    private struct Inputs {
        var entries: [PropertyObject] = []
        var types: [Registration<any NodeType>] = []

        func matches(_ other: Self) -> Bool {
            entries == other.entries && types.map(\.number) == other.types.map(\.number)
        }
    }

    /// Set when a newer change replaces a build, which stops before its next entry.
    private final class Superseded: Sendable {
        private let flag = Atomic(false)

        var isSet: Bool { flag.load(ordering: .relaxed) }

        func set() {
            flag.store(true, ordering: .relaxed)
        }
    }

    /// The entries of the last build.
    private var made: [Made] = []
    private var latest = Inputs()
    /// What the last finished build read: the same again, as on other components' changes, builds nothing, so an
    /// entry whose `make` failed does not make again.
    private var finished: Inputs?
    /// The build making nodes off the main actor, and what it read; one at a time.
    private var building: (inputs: Inputs, superseded: Superseded)?

    /// `render.display-nodes` or the registered node types may have changed: builds again, reusing what it made before;
    /// a build in progress stops and starts again after it.
    func update(entries: [PropertyObject], types: [Registration<any NodeType>]) {
        latest = Inputs(entries: entries, types: types)
        if let building {
            if !building.inputs.matches(latest) { building.superseded.set() }
            return
        }
        if let finished, finished.matches(latest) { return }
        build()
    }

    private func build() {
        let inputs = latest
        let slots = plan(inputs)
        var work: [Work] = []
        for (index, slot) in slots.enumerated() {
            if case .make(let made, let type) = slot { work.append(Work(slot: index, type: type, arguments: made.instance.arguments)) }
        }
        guard !work.isEmpty else { return finish(slots, of: inputs) }
        let superseded = Superseded()
        building = (inputs, superseded)
        let handoff = work
        Task { [weak self] in
            let outcomes = await offPool { () -> [Result<[any RenderNode], NodesNotMade>]? in
                var outcomes: [Result<[any RenderNode], NodesNotMade>] = []
                for item in handoff {
                    // Superseded: what it made goes here, off the main actor.
                    if superseded.isSet { return nil }
                    outcomes.append(Self.make(item.type, item.arguments))
                }
                return outcomes
            }
            guard let self else { return }
            building = nil
            if let outcomes {
                var slots = slots
                for (item, outcome) in zip(work, outcomes) {
                    guard case .make(var made, _) = slots[item.slot] else { continue }
                    switch outcome {
                    case .success(let nodes):
                        made.nodes = nodes
                        slots[item.slot] = .made(made)
                    case .failure(let failure):
                        slots[item.slot] = .skipped(type: made.instance.type, reason: failure.reason)
                    }
                }
                finish(slots, of: inputs)
            }
            // Superseded, even by a change back to what it read, or newer than it.
            if outcomes == nil || !inputs.matches(latest) { build() }
        }
    }

    /// A `make` of a build.
    private struct Work {
        var slot: Int
        var type: any NodeType
        var arguments: [String: PropertyValue]
    }

    private struct NodesNotMade: Error {
        var reason: String
    }

    private nonisolated static func make(_ type: any NodeType, _ arguments: [String: PropertyValue]) -> Result<[any RenderNode], NodesNotMade> {
        do {
            let nodes = try type.make(arguments)
            if nodes.isEmpty { return .failure(NodesNotMade(reason: "\(type.id) made no nodes")) }
            // Statistics list a Display entry's nodes only at a hook.
            if nodes.contains(where: { $0.descriptor.placement == .frame }) {
                return .failure(NodesNotMade(reason: "\(type.id) made a node placed in the Frame Graph"))
            }
            return .success(nodes)
        } catch {
            return .failure(NodesNotMade(reason: String(describing: error)))
        }
    }

    /// Each entry of `inputs`, reusing the nodes of the last build: first those of the same registration and arguments,
    /// in list order; then those the entry had at its index, if its type `update`s them with the new arguments.
    private func plan(_ inputs: Inputs) -> [Slot] {
        var slots: [Slot] = []
        var taken = [Bool](repeating: false, count: made.count)
        for (index, entry) in inputs.entries.enumerated() {
            guard case .string(let id) = entry["type"] else {
                slots.append(.skipped(type: "", reason: "no type"))
                continue
            }
            guard let registration = inputs.types.first(where: { $0.value.id == id }) else {
                slots.append(.skipped(type: id, reason: "no node type \(id)"))
                continue
            }
            let type = registration.value
            guard type.graph == .display else {
                slots.append(.skipped(type: id, reason: "frame node type in the Display list"))
                continue
            }
            var arguments: [String: PropertyValue] = [:]
            for parameter in type.parameters {
                arguments[parameter.name] = entry[parameter.name] ?? parameter.defaultValue
            }
            let instance = DisplayNodes.Instance(entry: index, type: id, arguments: arguments, isBypassed: entry["bypass"] == .bool(true))
            let wanted = Made(instance: instance, registration: registration.number, nodes: [])
            let matches = { (index: Int) in self.made[index].registration == wanted.registration && self.made[index].instance.arguments == arguments }
            if let reused = made.indices.first(where: { !taken[$0] && matches($0) }) {
                taken[reused] = true
                slots.append(.made(Made(instance: instance, registration: wanted.registration, nodes: made[reused].nodes)))
            } else {
                slots.append(.make(wanted, type: type))
            }
        }
        for (index, slot) in slots.enumerated() {
            guard case .make(var wanted, let type) = slot,
                  let earlier = made.indices.first(where: { !taken[$0] && made[$0].instance.entry == index }),
                  made[earlier].registration == wanted.registration,
                  type.update(made[earlier].nodes, with: wanted.instance.arguments) else { continue }
            taken[earlier] = true
            wanted.nodes = made[earlier].nodes
            slots[index] = .made(wanted)
        }
        return slots
    }

    private func finish(_ slots: [Slot], of inputs: Inputs) {
        finished = inputs
        var made: [Made] = []
        var statuses: [PlayerStatistics.NodeStatus] = []
        for (entry, slot) in slots.enumerated() {
            switch slot {
            case .made(let instance):
                made.append(instance)
            case .skipped(let type, let reason):
                FlowLog.graph.publish(.info, "display node entry left out: [\(entry)] \(reason)")
                // Off, it has nothing to explain; turned on, it is planned again.
                let isBypassed = inputs.entries[entry]["bypass"] == .bool(true)
                statuses.append(PlayerStatistics.NodeStatus(
                    id: type, position: .display(hook: nil, entry: entry), type: type.isEmpty ? nil : type,
                    skippedReason: isBypassed ? PlayerStatistics.NodeStatus.bypassedByUser : reason
                ))
            case .make:
                preconditionFailure("Entry \(entry) is not made")
            }
        }
        self.made = made
        let nodes = made.flatMap { instance in instance.nodes.map { DisplayNodes.Node($0, instance: instance.instance) } }
        let sameNodes = nodes.count == self.nodes.count
            && !zip(nodes, self.nodes).contains { $0.node !== $1.node || $0.instance != $1.instance }
        guard !sameNodes || statuses != self.statuses else { return }
        self.nodes = nodes
        self.statuses = statuses
        onChange?()
    }
}
