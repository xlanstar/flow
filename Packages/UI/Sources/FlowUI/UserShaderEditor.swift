import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os
import SwiftUI

/// The Processing page's list of user shaders (docs/settings.md#設定視窗): a row per imported file, the checked ones,
/// those with an entry in `render.display-nodes`, in its order, then the others by name; a row's `//!PARAM`s set its
/// first entry's arguments. Each edit is written to settings.json at once, a slider's once it settles. Files are imported
/// and removed only through the module's `ModuleFileList`.
@MainActor
@Observable
final class UserShaderEditor {
    /// A row: an imported file's node type, or an entry's type no module offers, e.g. a file removed in the Finder.
    struct Row: Equatable {
        /// The node type, which identifies the row.
        var type: String
        /// The file's name, else the type.
        var name: String
        var isChecked: Bool
        /// `nil` if not imported.
        var file: ModuleFileList.File?
    }

    @ObservationIgnored let model: SettingsModel
    @ObservationIgnored private let fileList: @MainActor () -> ModuleFileList?
    /// What the module imported, read again after an import or a removal.
    private(set) var files: [ModuleFileList.File] = []
    /// The row whose parameters show, by type.
    var selection: String?
    /// The row waiting for the user to confirm its removal, by type.
    var pendingRemoval: String?
    /// By entry of `render.display-nodes`, from `PlayerStatistics` while the Processing page shows
    /// (`ProcessingPipeline.displayEntries`).
    var statistics: [Int: UserShaderStatistics] = [:]

    static let name = PropertyKey<[PropertyObject]>.renderDisplayNodes.name

    /// - Parameter list: The module's, looked up on each use: `nil` while no module offers it, e.g. one turned off.
    init(model: SettingsModel, list: @escaping @MainActor () -> ModuleFileList?) {
        self.model = model
        fileList = list
    }

    var list: ModuleFileList? {
        fileList()
    }

    /// Reads the imported files again.
    func reload() {
        guard let list else { return }
        do {
            files = try list.files()
        } catch {
            SettingsModel.log.failure(.error, "listing user shaders failed", error)
            model.errorMessage = error.localizedDescription
        }
    }

    // MARK: Rows

    /// settings.json's `render.display-nodes`, with a moving slider's value.
    var entries: [PropertyObject] {
        [PropertyObject](propertyValue: model.sliderValue(Self.name)) ?? []
    }

    /// The types of the entries the section shows, each once, in list order: files', and those no module offers. Other
    /// modules' Display types are not user shaders.
    var checkedTypes: [String] {
        let fileTypes = Set(files.map(\.nodeType))
        let offered = Set(model.player.value(of: .renderNodeTypes).map(\.id))
        var types: [String] = []
        for entry in entries {
            guard case .string(let type) = entry["type"], fileTypes.contains(type) || !offered.contains(type), !types.contains(type) else { continue }
            types.append(type)
        }
        return types
    }

    var rows: [Row] {
        let checked = checkedTypes
        let byType = Dictionary(files.map { ($0.nodeType, $0) }, uniquingKeysWith: { first, _ in first })
        return checked.map { Row(type: $0, name: byType[$0]?.name ?? $0, isChecked: true, file: byType[$0]) }
            + files.filter { !checked.contains($0.nodeType) }.map { Row(type: $0.nodeType, name: $0.name, isChecked: false, file: $0) }
    }

    /// The file's name, else `type`.
    func name(of type: String) -> String {
        files.first { $0.nodeType == type }?.name ?? type
    }

    /// Checked, an entry of it with its parameters' defaults runs after the others; unchecked, every entry of it leaves.
    subscript(isChecked type: String) -> Bool {
        get { checkedTypes.contains(type) }
        set {
            var entries = entries.filter { $0["type"] != .string(type) }
            if newValue { entries.append(newEntry(type)) }
            write(entries)
            if !newValue, selection == type, !files.contains(where: { $0.nodeType == type }) { selection = nil }
        }
    }

    subscript(isSelected type: String) -> Bool {
        get { selection == type }
        set {
            if newValue {
                selection = type
            } else if selection == type {
                selection = nil
            }
        }
    }

    /// Dragged rows: only checked ones move, and stay above the unchecked.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let checked = checkedTypes
        var types = rows.map(\.type)
        types.move(fromOffsets: source, toOffset: destination)
        let moved = types.filter(checked.contains)
        if moved != checked { reorder(moved) }
    }

    /// Up (`-1`) or down (`1`) a checked row stays among the checked.
    func canMove(_ type: String, by offset: Int) -> Bool {
        let checked = checkedTypes
        guard let index = checked.firstIndex(of: type) else { return false }
        return checked.indices.contains(index + offset)
    }

    /// One row up (`-1`) or down (`1`), for VoiceOver and the context menu.
    func move(_ type: String, by offset: Int) {
        guard canMove(type, by: offset) else { return }
        var checked = checkedTypes
        let index = checked.firstIndex(of: type) ?? 0
        checked.swapAt(index, index + offset)
        reorder(checked)
    }

    /// The section's entries regrouped by `types`, each type's in their order, in the places they held; other entries
    /// stay where they are.
    private func reorder(_ types: [String]) {
        var entries = entries
        let shown = Set(types)
        let places = entries.indices.filter { index in entries[index]["type"].flatMap { String(propertyValue: $0) }.map(shown.contains) == true }
        let moved = types.flatMap { type in places.map { entries[$0] }.filter { $0["type"] == .string(type) } }
        for (place, entry) in zip(places, moved) {
            entries[place] = entry
        }
        write(entries)
    }

    /// An entry of `type` with its parameters' defaults.
    private func newEntry(_ type: String) -> PropertyObject {
        var entry: PropertyObject = ["type": .string(type), "bypass": .bool(false)]
        for parameter in files.first(where: { $0.nodeType == type })?.parameters ?? [] {
            entry[parameter.name] = parameter.defaultValue
        }
        return entry
    }

    // MARK: Files

    /// The files of `urls` the list takes, imported in order and checked after the others; a failure stops there and
    /// says why. The last one imported is selected.
    func importFiles(_ urls: [URL]) {
        guard let list else { return }
        var imported: [String] = []
        defer {
            reload()
            var entries = entries
            for name in imported {
                guard let type = files.first(where: { $0.name == name })?.nodeType, !entries.contains(where: { $0["type"] == .string(type) }) else { continue }
                entries.append(newEntry(type))
            }
            if entries != self.entries { write(entries) }
            if let name = imported.last, let file = files.first(where: { $0.name == name }) { selection = file.nodeType }
        }
        for url in urls where accepts(url) {
            do {
                try imported.append(list.importFile(url))
            } catch {
                SettingsModel.log.failure(.error, "import \(url.lastPathComponent) failed", error)
                model.errorMessage = error.localizedDescription
                return
            }
        }
    }

    /// A local file of the list's extensions: a dropped web link would be downloaded on the main actor.
    func accepts(_ url: URL) -> Bool {
        url.isFileURL && list?.fileExtensions.contains { $0.caseInsensitiveCompare(url.pathExtension) == .orderedSame } == true
    }

    /// Deletes the imported file of `type`, if any, and every entry of it.
    func remove(_ type: String) {
        if let file = files.first(where: { $0.nodeType == type }), let list {
            do {
                try list.remove(file.name)
            } catch {
                SettingsModel.log.failure(.error, "remove \(file.name) failed", error)
                model.errorMessage = error.localizedDescription
                return
            }
        }
        let entries = entries
        let kept = entries.filter { $0["type"] != .string(type) }
        if kept != entries { write(kept) }
        if selection == type { selection = nil }
        reload()
    }

    /// The imported files' folder, made if missing, to show in Finder; says why if it cannot.
    func directory() -> URL? {
        do {
            return try list?.directory()
        } catch {
            SettingsModel.log.failure(.error, "user shader folder failed", error)
            model.errorMessage = error.localizedDescription
            return nil
        }
    }

    /// The − button and the Delete key: asks first.
    func removeSelection() {
        pendingRemoval = selection
    }

    /// Whether removing `type` deletes a file, rather than only taking entries off the list.
    func isImported(_ type: String) -> Bool {
        files.contains { $0.nodeType == type }
    }

    /// The confirmation shows; set to `false` to dismiss it.
    var isConfirmingRemoval: Bool {
        get { pendingRemoval != nil }
        set { if !newValue { pendingRemoval = nil } }
    }

    // MARK: Statistics

    /// Takes playback's `statistics` by entry; changes only what differs, so an unchanged read redraws nothing.
    func update(statistics: [Int: UserShaderStatistics]) {
        if statistics != self.statistics { self.statistics = statistics }
    }

    /// What playback reports for the row's first entry, if that entry still holds the type it reported: the list may
    /// have changed since.
    func statistics(of type: String) -> UserShaderStatistics? {
        guard let index = firstEntry(of: type), let statistics = statistics[index], statistics.type == type else { return nil }
        return statistics
    }

    // MARK: Parameters

    /// `type`'s parameter `name`; `nil` if it has none.
    func parameter(of type: String, named name: String) -> NodeParameter? {
        files.first { $0.nodeType == type }?.parameters.first { $0.name == name }
    }

    /// A `.number` parameter of `type`'s first entry (`NodeParameter.numberValue`); written once the slider settles, or
    /// at once from a field.
    subscript(number type: String, parameter name: String) -> Double {
        get {
            let parameter = parameter(of: type, named: name)
            return argument(type, name).flatMap { Double(propertyValue: $0) } ?? parameter.flatMap { Double(propertyValue: $0.defaultValue) } ?? 0
        }
        set {
            guard let parameter = parameter(of: type, named: name), let value = parameter.numberValue(newValue),
                  let index = firstEntry(of: type) else { return }
            var entries = entries
            entries[index][name] = value
            if parameter.isUnbounded {
                write(entries)
            } else {
                model.setSlider(Self.name, to: entries.propertyValue)
            }
        }
    }

    /// A `.choice` parameter of `type`'s first entry, an `ENUM`, by its name.
    subscript(choice type: String, parameter name: String) -> String {
        get {
            guard let parameter = parameter(of: type, named: name), case .choice(let choices) = parameter.kind else { return "" }
            if case .string(let choice) = argument(type, name), choices.contains(choice) { return choice }
            return String(propertyValue: parameter.defaultValue) ?? ""
        }
        set { update(type, name, to: .string(newValue)) }
    }

    /// Set on `type`'s first entry to other than its default.
    func isAdjusted(_ type: String, parameter: NodeParameter) -> Bool {
        guard let value = argument(type, parameter.name) else { return false }
        return parameter.normalize(value) != parameter.defaultValue
    }

    /// Back to its default, at once.
    func reset(_ type: String, parameter: NodeParameter) {
        update(type, parameter.name, to: parameter.defaultValue)
    }

    // MARK: Writing

    private func firstEntry(of type: String) -> Int? {
        entries.firstIndex { $0["type"] == .string(type) }
    }

    private func argument(_ type: String, _ name: String) -> PropertyValue? {
        firstEntry(of: type).flatMap { entries[$0][name] }
    }

    private func update(_ type: String, _ name: String, to value: PropertyValue) {
        var entries = entries
        guard let index = firstEntry(of: type), entries[index][name] != value else { return }
        entries[index][name] = value
        write(entries)
    }

    private func write(_ entries: [PropertyObject]) {
        model.set(Self.name, to: entries.propertyValue)
    }
}
