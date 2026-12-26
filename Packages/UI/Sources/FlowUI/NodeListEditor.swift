import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os
import SwiftUI

/// A list of the Processing page, `render.frame-nodes` or `render.display-nodes` (docs/settings.md#設定視窗): entries
/// added from `render.node-types`, removed, reordered, turned off, and their parameters edited, each written to
/// settings.json at once; a slider once it settles, as on other pages. Rows are entries by position: entries carry no
/// identity of their own.
@MainActor
@Observable
final class NodeListEditor {
    @ObservationIgnored let model: SettingsModel
    /// The graph the list's entries run in.
    @ObservationIgnored let graph: NodeGraph
    /// The row whose parameters show; `nil` for none.
    var selection: Int?
    /// By row, from `PlayerStatistics` while the Processing page shows (`ProcessingPipeline`).
    private(set) var statistics: [Int: NodeEntryStatistics] = [:]

    init(model: SettingsModel, graph: NodeGraph) {
        self.model = model
        self.graph = graph
    }

    /// The list's setting.
    static func name(of graph: NodeGraph) -> String {
        switch graph {
        case .frame: PropertyKey<[PropertyObject]>.renderFrameNodes.name
        case .display: PropertyKey<[PropertyObject]>.renderDisplayNodes.name
        }
    }

    private var name: String {
        Self.name(of: graph)
    }

    // MARK: Types

    /// What modules offer.
    var types: [PlayerNodeType] {
        model.player.value(of: .renderNodeTypes)
    }

    /// The addable types of the list's graph by the module that offers them, titled with its name, each group and its
    /// types in `types` order, for the add menu.
    var addableTypes: [(source: String, types: [PlayerNodeType])] {
        var groups: [(source: String, types: [PlayerNodeType])] = []
        for type in types where type.graph == graph && type.isAddable {
            let source = type.module.map(model.moduleName) ?? ""
            if let index = groups.firstIndex(where: { $0.source == source }) {
                groups[index].types.append(type)
            } else {
                groups.append((source, [type]))
            }
        }
        return groups
    }

    /// Worth showing: a module offers types for it, or entries wait for one that does.
    var isOffered: Bool {
        types.contains { $0.graph == graph } || !nodes.isEmpty
    }

    /// The type of the entry at `index`; `nil` if no module offers it now, e.g. one turned off.
    func type(at index: Int) -> PlayerNodeType? {
        guard case .string(let id) = node(at: index)["type"] else { return nil }
        return types.first { $0.id == id }
    }

    /// The entry's `type`, for a row whose type no module offers.
    func typeID(at index: Int) -> String {
        String(propertyValue: node(at: index)["type"] ?? .null) ?? ""
    }

    /// The module that offers the entry's type; for a type none offers now, the one in `modules.list` it belongs to,
    /// e.g. turned off: the ids of a third-party module's types start with its own and a dot.
    func module(at index: Int) -> PlayerModule? {
        let modules = model.player.value(of: .modulesList)
        if let type = type(at: index) { return modules.first { $0.id == type.module } }
        let id = typeID(at: index)
        return modules.filter { id.hasPrefix($0.id + ".") }.max { $0.id.count < $1.id.count }
    }

    // MARK: Entries

    /// settings.json's, with a moving slider's value.
    var nodes: [PropertyObject] {
        [PropertyObject](propertyValue: model.sliderValue(name)) ?? []
    }

    /// Appended with its parameters' defaults, and selected to show them.
    func add(_ type: PlayerNodeType) {
        append([Self.entry(type.id, parameters: type.parameters)])
    }

    /// On, with the defaults of `parameters`.
    static func entry(_ type: String, parameters: [NodeParameter]) -> PropertyObject {
        var entry: PropertyObject = ["type": .string(type), "bypass": .bool(false)]
        for parameter in parameters {
            entry[parameter.name] = parameter.defaultValue
        }
        return entry
    }

    /// After the others, the last one selected.
    func append(_ entries: [PropertyObject]) {
        guard !entries.isEmpty else { return }
        let nodes = nodes + entries
        write(nodes)
        selection = nodes.count - 1
    }

    func remove(at index: Int) {
        guard nodes.indices.contains(index) else { return }
        rearrange(nodes.indices.filter { $0 != index })
    }

    /// Every entry of `type`.
    func removeEntries(ofType type: String) {
        let kept = nodes.indices.filter { typeID(at: $0) != type }
        if kept.count < nodes.count { rearrange(kept) }
    }

    /// The − button and the Delete key.
    func removeSelection() {
        if let selection { remove(at: selection) }
    }

    /// Dragged rows.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var rows = Array(nodes.indices)
        rows.move(fromOffsets: source, toOffset: destination)
        rearrange(rows)
    }

    /// Keeps the entries at `rows`, in that order. The selection and, until the next read, what playback measured go with
    /// their rows.
    private func rearrange(_ rows: [Int]) {
        let nodes = nodes
        write(rows.map { nodes[$0] })
        if let selection { self.selection = rows.firstIndex(of: selection) }
        var statistics: [Int: NodeEntryStatistics] = [:]
        for (row, earlier) in rows.enumerated() {
            statistics[row] = self.statistics[earlier]
        }
        self.statistics = statistics
    }

    /// Up (`-1`) or down (`1`) a row stays in the list.
    func canMove(at index: Int, by offset: Int) -> Bool {
        nodes.indices.contains(index) && nodes.indices.contains(index + offset)
    }

    /// One row up (`-1`) or down (`1`), for VoiceOver and the context menu.
    func move(at index: Int, by offset: Int) {
        guard canMove(at: index, by: offset) else { return }
        move(fromOffsets: [index], toOffset: offset > 0 ? index + offset + 1 : index + offset)
    }

    subscript(isSelected index: Int) -> Bool {
        get { selection == index }
        set {
            if newValue {
                selection = index
            } else if selection == index {
                selection = nil
            }
        }
    }

    /// Not bypassed; off, the entry keeps its place and parameters.
    subscript(isOn index: Int) -> Bool {
        get { node(at: index)["bypass"] != .bool(true) }
        set { update(index, "bypass", to: .bool(!newValue)) }
    }

    // MARK: Statistics

    /// Takes playback's `statistics` by entry; changes only what differs, so an unchanged read redraws nothing.
    func update(statistics: [Int: NodeEntryStatistics]) {
        if statistics != self.statistics { self.statistics = statistics }
    }

    /// What playback reports for the entry, if it still holds the type it reported: the list may have changed since.
    func statistics(at index: Int) -> NodeEntryStatistics? {
        guard let statistics = statistics[index], statistics.type == typeID(at: index) else { return nil }
        return statistics
    }

    /// Why the entry has no effect; `nil` while any of its nodes runs, or if the user turned it off.
    func problem(at index: Int) -> NodeProblem? {
        guard type(at: index) != nil else {
            if let module = module(at: index), module.isDisabled {
                return NodeProblem(message: .flowUI("Unavailable: \(module.name) is turned off. Turn it on in Modules."))
            }
            return NodeProblem(
                message: .flowUI("Unavailable: no module offers this node. Its module is off or not installed, or its file was removed.")
            )
        }
        guard self[isOn: index], let statistics = statistics(at: index) else { return nil }
        if let reason = statistics.bypassReason {
            // Only the Frame Graph has other reasons, e.g. a script error.
            guard graph == .display else { return NodeProblem(message: .flowUI("Bypassed: \(reason)")) }
            return NodeProblem(
                message: .flowUI("Bypassed: too slow for this video. Flow tries again once you change its settings or open another video."),
                detail: reason
            )
        }
        guard !statistics.isRunning, !statistics.skipReasons.isEmpty else { return nil }
        let reasons = statistics.skipReasons.joined(separator: "\n")
        guard !statistics.hooks.isEmpty else { return NodeProblem(message: .flowUI("Skipped: \(reasons)")) }
        // Its nodes were left out at their hooks: not an error for an upscaler with nothing to scale.
        return NodeProblem(
            message: .flowUI("No effect right now: none of its steps run with the current video, window size, and settings."),
            detail: reasons
        )
    }

    // MARK: Parameters

    /// A `.number` parameter (`NodeParameter.numberValue`); written once the slider settles, or at once from a field.
    subscript(number index: Int, parameter name: String) -> Double {
        get { Double(propertyValue: argument(index, name)) ?? 0 }
        set {
            guard let parameter = parameter(index, name), let value = parameter.numberValue(newValue) else { return }
            var nodes = nodes
            guard nodes.indices.contains(index) else { return }
            nodes[index][name] = value
            if parameter.isUnbounded {
                write(nodes)
            } else {
                model.setSlider(self.name, to: nodes.propertyValue)
            }
        }
    }

    /// A `.bool` parameter.
    subscript(flag index: Int, parameter name: String) -> Bool {
        get { Bool(propertyValue: argument(index, name)) ?? false }
        set { update(index, name, to: .bool(newValue)) }
    }

    /// A `.choice` or `.file` parameter; `""` for no file.
    subscript(string index: Int, parameter name: String) -> String {
        get { String(propertyValue: argument(index, name)) ?? "" }
        set { update(index, name, to: .string(newValue)) }
    }

    /// The parameter differs from its default, counting a slider's value waiting to be written.
    func isAdjusted(_ index: Int, parameter name: String) -> Bool {
        parameter(index, name).map { argument(index, name) != $0.defaultValue } ?? false
    }

    /// Back to its default, at once.
    func reset(_ index: Int, parameter name: String) {
        guard let parameter = parameter(index, name) else { return }
        update(index, name, to: parameter.defaultValue)
    }

    /// What a `.choice` or `.file` parameter's picker offers: the choices, or none and the files imported, with the
    /// entry's value if it is none of them, e.g. a file removed.
    func options(_ index: Int, parameter: NodeParameter) -> [String] {
        let options = switch parameter.kind {
        case .choice(let choices): choices
        case .file: [""] + (type(at: index)?.files[parameter.name] ?? [])
        case .number, .bool: [String]()
        }
        let value = self[string: index, parameter: parameter.name]
        return options.contains(value) ? options : options + [value]
    }

    /// Imports the file at `url` through the module's importer and picks it; `render.node-types` lists it by then.
    /// Picks nothing if the row no longer holds the importer's type, e.g. settings.json changed while the panel showed.
    func importFile(_ url: URL, with importer: NodeFileImporter, at index: Int) {
        do {
            let name = try importer.importFile(url)
            guard typeID(at: index) == importer.nodeType else { return }
            update(index, importer.parameter, to: .string(name))
        } catch {
            SettingsModel.log.failure(.error, "import \(url.lastPathComponent) failed", error)
            model.errorMessage = error.localizedDescription
        }
    }

    // MARK: Writing

    private func node(at index: Int) -> PropertyObject {
        let nodes = nodes
        return nodes.indices.contains(index) ? nodes[index] : PropertyObject()
    }

    private func parameter(_ index: Int, _ name: String) -> NodeParameter? {
        type(at: index)?.parameters.first { $0.name == name }
    }

    /// The value the entry plays with: its own if the parameter takes it, else the default.
    private func argument(_ index: Int, _ name: String) -> PropertyValue {
        guard let parameter = parameter(index, name) else { return .null }
        return node(at: index)[name].flatMap(parameter.normalize) ?? parameter.defaultValue
    }

    private func update(_ index: Int, _ key: String, to value: PropertyValue) {
        var nodes = nodes
        guard nodes.indices.contains(index), nodes[index][key] != value else { return }
        nodes[index][key] = value
        write(nodes)
    }

    private func write(_ nodes: [PropertyObject]) {
        model.set(name, to: nodes.propertyValue)
    }
}
