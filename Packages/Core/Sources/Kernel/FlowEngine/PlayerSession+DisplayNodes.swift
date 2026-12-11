import FlowComponents
import FlowController
import FlowGraph
import FlowModuleAPI
import FlowPlayerAPI

// docs/architecture/rendering.md#hook-points: the Display Graph follows the nodes modules register, the instances of
// `render.display-nodes`, and the properties they read.
extension PlayerSession {
    /// What the Display Graph is offered: the nodes modules register, in preference order, then those of
    /// `render.display-nodes`.
    var offeredDisplayNodes: [DisplayNodes.Node] {
        store.registrations((any RenderNode).self).map { DisplayNodes.Node($0.value, owner: $0.owner.id) } + displayNodeInstances.nodes
    }

    /// Hands the binding each build of `render.display-nodes`, starting with the current list.
    func observeDisplayNodeInstances() {
        displayNodeInstances.onChange = { [weak self] in self?.updateDisplayNodes() }
        displayNodeEntriesChanged()
    }

    /// `render.display-nodes` or the registered node types may have changed.
    func displayNodeEntriesChanged() {
        displayNodeInstances.update(entries: player.value(of: .renderDisplayNodes), types: store.registrations((any NodeType).self))
    }

    /// The registered node types may have changed: updates once this main-actor turn's registrations are in, so a type
    /// unregistered and registered again, e.g. a shader imported again, keeps its entries' nodes until it makes new ones.
    func nodeTypesChanged() {
        let revision = store.revision
        Task { [weak self] in
            // The turn's last change updates.
            guard let self, store.revision == revision, !isShutDown else { return }
            displayNodeEntriesChanged()
        }
    }

    /// The same route: has the binding compile with the nodes registered and made now.
    func updateDisplayNodes() {
        guard let binding else { return }
        let nodes = offeredDisplayNodes
        guard binding.setNodes(nodes, options: DisplayOptions(player, nodes: nodes)) else { return }
        observeNodeProperties()
    }

    /// Recompiles when a property `binding`'s nodes read changes (`NodeDescriptor.properties`).
    func observeNodeProperties() {
        nodePropertyObservers = DisplayNodes.propertyNames(of: binding?.nodes.map(\.node) ?? []).map { name in
            player.observe(property: name) { [weak self] _ in self?.recompileDisplay() }
        }
    }
}
