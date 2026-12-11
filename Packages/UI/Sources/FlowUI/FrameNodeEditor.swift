import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os
import SwiftUI

/// The Processing page's list of `render.frame-nodes` (docs/settings.md#設定視窗): entries added from `render.node-types`,
/// removed, reordered, bypassed, and their parameters edited, each written to settings.json at once; a slider once it
/// settles, as on other pages. Rows are entries by position: entries carry no identity of their own.
@MainActor
@Observable
final class FrameNodeEditor {
    @ObservationIgnored let model: SettingsModel
    /// The row whose parameters show; `nil` for none.
    var selection: Int?
    /// By row, from `PlayerStatistics` while the Processing page shows (`ProcessingPipeline.frameNodes`).
    var statistics: [FrameNodeStatistics] = []

    static let name = PropertyKey<[PropertyObject]>.renderFrameNodes.name

    init(model: SettingsModel) {
        self.model = model
    }

    // MARK: Types

    /// What modules offer.
    var types: [PlayerNodeType] {
        model.player.value(of: .renderNodeTypes)
    }

    /// The `types` this list takes: a Display type's entry would be left out.
    var frameTypes: [PlayerNodeType] {
        types.filter { $0.graph == .frame }
    }

    /// The addable `frameTypes` by runtime, each group and its types in `types` order, for the add menu.
    var typesByRuntime: [(runtime: String, types: [PlayerNodeType])] {
        var groups: [(runtime: String, types: [PlayerNodeType])] = []
        for type in frameTypes where type.isAddable {
            if let index = groups.firstIndex(where: { $0.runtime == type.runtime }) {
                groups[index].types.append(type)
            } else {
                groups.append((type.runtime, [type]))
            }
        }
        return groups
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

    // MARK: Entries

    /// settings.json's, with a moving slider's value.
    var nodes: [PropertyObject] {
        [PropertyObject](propertyValue: model.sliderValue(Self.name)) ?? []
    }

    /// Appended with its parameters' defaults, and selected to show them.
    func add(_ type: PlayerNodeType) {
        var node: PropertyObject = ["type": .string(type.id), "bypass": .bool(false)]
        for parameter in type.parameters {
            node[parameter.name] = parameter.defaultValue
        }
        let nodes = nodes + [node]
        write(nodes)
        selection = nodes.count - 1
    }

    func remove(at index: Int) {
        var nodes = nodes
        guard nodes.indices.contains(index) else { return }
        nodes.remove(at: index)
        write(nodes)
        // Until the next read, rows keep what playback measured for them.
        if statistics.indices.contains(index) { statistics.remove(at: index) }
        if let selection {
            self.selection = selection == index ? nil : selection > index ? selection - 1 : selection
        }
    }

    /// The − button and the Delete key.
    func removeSelection() {
        if let selection { remove(at: selection) }
    }

    /// Dragged rows; the selection moves with its row.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var nodes = nodes
        var rows = Array(nodes.indices)
        nodes.move(fromOffsets: source, toOffset: destination)
        rows.move(fromOffsets: source, toOffset: destination)
        write(nodes)
        if let selection { self.selection = rows.firstIndex(of: selection) }
        if !statistics.isEmpty {
            statistics = rows.map { statistics.indices.contains($0) ? statistics[$0] : FrameNodeStatistics() }
        }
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

    subscript(isBypassed index: Int) -> Bool {
        get { Bool(propertyValue: node(at: index)["bypass"] ?? .null) ?? false }
        set { update(index, "bypass", to: .bool(newValue)) }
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
                model.setSlider(Self.name, to: nodes.propertyValue)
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
        guard let parameter = parameter(index, name) else { return false }
        return parameter.normalize(argument(index, name)) != parameter.defaultValue
    }

    /// Back to its default, at once.
    func reset(_ index: Int, parameter name: String) {
        guard let parameter = parameter(index, name) else { return }
        update(index, name, to: parameter.defaultValue)
    }

    /// What a `.choice` or `.file` parameter's picker offers: the choices, or none and the files imported; with the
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

    /// The entry's value, else the parameter's default.
    private func argument(_ index: Int, _ name: String) -> PropertyValue {
        node(at: index)[name] ?? parameter(index, name)?.defaultValue ?? .null
    }

    private func update(_ index: Int, _ key: String, to value: PropertyValue) {
        var nodes = nodes
        guard nodes.indices.contains(index), nodes[index][key] != value else { return }
        nodes[index][key] = value
        write(nodes)
    }

    private func write(_ nodes: [PropertyObject]) {
        model.set(Self.name, to: nodes.propertyValue)
    }
}
