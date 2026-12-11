public import FlowPlayerAPI
public import Foundation

/// A kind of node users add to `render.frame-nodes` or `render.display-nodes` (by `graph`), each entry an instance with
/// its own arguments, e.g. a VapourSynth script; registered with `ComponentRegistry.register(_:)` and listed in
/// `render.node-types`. Nodes a module offers without arguments (scalers, sharpening) register as `RenderNode`s instead.
public protocol NodeType: Sendable {
    /// What entries name in `type`, e.g. `vapoursynth.script`; unique among registered types.
    var id: String { get }
    var title: LocalizedStringResource { get }
    /// The runtime of the nodes `make` returns.
    var runtime: RuntimeID { get }
    /// The graph its instances run in, known without `make`; `.frame` by default.
    var graph: NodeGraph { get }
    /// Keys of its entries besides `type` and `bypass`, which no parameter takes.
    var parameters: [NodeParameter] { get }
    /// Whether users add its entries; `false` for one the module writes itself, e.g. SVP's, which editors do not offer.
    var isAddable: Bool { get }
    /// Any thread but the main actor, possibly several at once; may block. The nodes of one entry, from its arguments
    /// normalized by `parameters` (one per parameter, keyed by name); each node's `descriptor.placement`, in `graph`,
    /// decides where it runs, e.g. one per pass of a shader.
    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode]
    /// Whether `nodes`, which `make` returned for an instance, take its changed `arguments` instead of being made again;
    /// `false` by default. Must not block, e.g. compile; a Display node receives them through `NodeContext.arguments` in
    /// `configure` and must not change what `encode` reads, which an earlier plan may still use.
    @MainActor func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool
    /// Control plane. The names the `.file` parameter `parameter` takes now: the files imported for it, e.g. into the
    /// module's storage; listed in `render.node-types`. Imports go through a UI-only importer (`FlowModuleUI`), never a
    /// path in an entry. Called on the main actor at every component change, from launch on: return a list kept in
    /// memory, refreshed on import, rather than reading the disk or making `ModuleContext.storage`'s directory.
    func files(for parameter: String) -> [String]
}

extension NodeType {
    public var graph: NodeGraph {
        .frame
    }

    public var isAddable: Bool {
        true
    }

    @MainActor public func update(_ nodes: [any RenderNode], with arguments: [String: PropertyValue]) -> Bool {
        false
    }

    /// None: a type without `.file` parameters.
    public func files(for parameter: String) -> [String] {
        []
    }

    /// Why entries cannot hold `parameters`: two of one name, one named `type` or `bypass`, a number range that is not
    /// finite or, for an integer, not within `Int`, or a default that `NodeParameter.normalize` rejects or changes; `nil`
    /// if they can. Every `ComponentRegistry` stops on it at
    /// registration, so a module's tests catch what the app would.
    public var parameterProblem: String? {
        let names = parameters.map(\.name)
        if Set(names).count != names.count { return "Node type \(id) has parameters of the same name" }
        if names.contains("type") || names.contains("bypass") { return "Node type \(id) has a parameter named type or bypass" }
        for parameter in parameters {
            // Editors and the controller convert numbers in the range; an infinite or out-of-`Int` bound traps there.
            if case .number(let range, let isInteger) = parameter.kind,
               !range.lowerBound.isFinite || !range.upperBound.isFinite
               || isInteger && (Int(exactly: range.lowerBound.rounded()) == nil || Int(exactly: range.upperBound.rounded()) == nil) {
                return "Range of \(id).\(parameter.name) is not finite or not within Int"
            }
            if parameter.normalize(parameter.defaultValue) != parameter.defaultValue {
                return "Default of \(id).\(parameter.name) does not normalize to itself"
            }
        }
        return nil
    }
}
