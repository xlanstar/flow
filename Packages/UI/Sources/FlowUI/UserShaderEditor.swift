import FlowDiagnostics
import FlowModuleUI
import FlowPlayerAPI
import Foundation
import Observation
import os
import SwiftUI

/// The Processing page's list of user shaders (docs/settings.md#設定視窗): a row per imported file, the checked ones
/// in `render.user-shaders` order, then the others by name; their `//!PARAM`s set in `render.user-shader-opts`, one name
/// for every shader that has it. Each edit is written to settings.json at once, a slider's once it settles. Files are
/// imported and removed only through the module's `ModuleFileList`.
@MainActor
@Observable
final class UserShaderEditor {
    /// A row: an imported file, or a name the list holds without one, e.g. a file removed in the Finder.
    struct Row: Equatable {
        var name: String
        var isChecked: Bool
        /// `nil` if not imported.
        var file: ModuleFileList.File?
    }

    @ObservationIgnored let model: SettingsModel
    @ObservationIgnored private let fileList: @MainActor () -> ModuleFileList?
    /// What the module imported, read again after an import or a removal.
    private(set) var files: [ModuleFileList.File] = []
    /// The row whose parameters show, by name.
    var selection: String?
    /// The file waiting for the user to confirm its removal.
    var pendingRemoval: String?
    /// Why the module leaves listed shaders out, by name, e.g. a compile error; read while the Processing page shows.
    var buildProblems: [String: String] = [:]
    /// By name, from `PlayerStatistics` while the Processing page shows (`ProcessingPipeline.userShaders`).
    var statistics: [String: UserShaderStatistics] = [:]

    static let name = PropertyKey<[String]>.renderUserShaders.name
    static let optionsName = PropertyKey<PropertyObject>.renderUserShaderOpts.name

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

    /// settings.json's `render.user-shaders`.
    var checkedNames: [String] {
        [String](propertyValue: model.value(Self.name)) ?? []
    }

    var rows: [Row] {
        let checked = checkedNames
        let byName = Dictionary(files.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return checked.map { Row(name: $0, isChecked: true, file: byName[$0]) }
            + files.filter { !checked.contains($0.name) }.map { Row(name: $0.name, isChecked: false, file: $0) }
    }

    /// Checked, it runs after the others checked; unchecked, it leaves the list.
    subscript(isChecked name: String) -> Bool {
        get { checkedNames.contains(name) }
        set {
            var names = checkedNames.filter { $0 != name }
            if newValue { names.append(name) }
            write(names)
            if !newValue, selection == name, !files.contains(where: { $0.name == name }) { selection = nil }
        }
    }

    subscript(isSelected name: String) -> Bool {
        get { selection == name }
        set {
            if newValue {
                selection = name
            } else if selection == name {
                selection = nil
            }
        }
    }

    /// Dragged rows: only checked ones move, and stay above the unchecked.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let checked = checkedNames
        var names = rows.map(\.name)
        names.move(fromOffsets: source, toOffset: destination)
        let moved = names.filter(checked.contains)
        if moved != checked { write(moved) }
    }

    /// Up (`-1`) or down (`1`) a checked row stays among the checked.
    func canMove(_ name: String, by offset: Int) -> Bool {
        let checked = checkedNames
        guard let index = checked.firstIndex(of: name) else { return false }
        return checked.indices.contains(index + offset)
    }

    /// One row up (`-1`) or down (`1`), for VoiceOver and the context menu.
    func move(_ name: String, by offset: Int) {
        guard canMove(name, by: offset) else { return }
        var checked = checkedNames
        let index = checked.firstIndex(of: name) ?? 0
        checked.swapAt(index, index + offset)
        write(checked)
    }

    // MARK: Files

    /// The files of `urls` the list takes, imported in order and checked after the others; a failure stops there and
    /// says why.
    func importFiles(_ urls: [URL]) {
        guard let list else { return }
        var names = checkedNames
        defer {
            reload()
            if names != checkedNames { write(names) }
        }
        for url in urls where accepts(url) {
            do {
                let name = try list.importFile(url)
                if !names.contains(name) { names.append(name) }
                selection = name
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

    /// Deletes the imported file and takes it off the list.
    func remove(_ name: String) {
        if files.contains(where: { $0.name == name }), let list {
            do {
                try list.remove(name)
            } catch {
                SettingsModel.log.failure(.error, "remove \(name) failed", error)
                model.errorMessage = error.localizedDescription
                return
            }
        }
        let names = checkedNames
        if names.contains(name) { write(names.filter { $0 != name }) }
        if selection == name { selection = nil }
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

    /// Whether removing `name` deletes a file, rather than only taking a name off the list.
    func isImported(_ name: String) -> Bool {
        files.contains { $0.name == name }
    }

    /// The confirmation shows; set to `false` to dismiss it.
    var isConfirmingRemoval: Bool {
        get { pendingRemoval != nil }
        set { if !newValue { pendingRemoval = nil } }
    }

    // MARK: Problems

    /// Reads why the module leaves shaders out, and takes playback's `statistics` by name; changes only what differs, so
    /// an unchanged read redraws nothing.
    func update(statistics: [String: UserShaderStatistics]) {
        let problems = list?.problems() ?? [:]
        if problems != buildProblems { buildProblems = problems }
        if statistics != self.statistics { self.statistics = statistics }
    }

    // MARK: Parameters

    /// settings.json's, with a moving slider's value.
    var options: PropertyObject {
        PropertyObject(propertyValue: model.sliderValue(Self.optionsName)) ?? PropertyObject()
    }

    /// `shader`'s parameter `name`; `nil` if it has none.
    func parameter(of shader: String, named name: String) -> NodeParameter? {
        files.first { $0.name == shader }?.parameters.first { $0.name == name }
    }

    /// A `.number` parameter of `shader` (`NodeParameter.numberValue`); written once the slider settles, or at once from
    /// a field.
    subscript(number shader: String, parameter name: String) -> Double {
        get {
            let parameter = parameter(of: shader, named: name)
            return options[name].flatMap { Double(propertyValue: $0) } ?? parameter.flatMap { Double(propertyValue: $0.defaultValue) } ?? 0
        }
        set {
            guard let parameter = parameter(of: shader, named: name), let value = parameter.numberValue(newValue) else { return }
            var options = options
            options[parameter.name] = value
            if parameter.isUnbounded {
                model.set(Self.optionsName, to: options.propertyValue)
            } else {
                model.setSlider(Self.optionsName, to: options.propertyValue)
            }
        }
    }

    /// A `.choice` parameter of `shader`, an `ENUM`, by its name; the value may also be its index, as in mpv.
    subscript(choice shader: String, parameter name: String) -> String {
        get {
            guard let parameter = parameter(of: shader, named: name), case .choice(let choices) = parameter.kind else { return "" }
            switch options[name] {
            case .string(let choice) where choices.contains(choice): return choice
            case .int(let index) where choices.indices.contains(index): return choices[index]
            default: return String(propertyValue: parameter.defaultValue) ?? ""
            }
        }
        set { writeOption(name, .string(newValue)) }
    }

    /// Set in `render.user-shader-opts` to other than `shader`'s default.
    func isAdjusted(_ shader: String, parameter: NodeParameter) -> Bool {
        guard let value = options[parameter.name] else { return false }
        if case .choice = parameter.kind {
            return self[choice: shader, parameter: parameter.name] != String(propertyValue: parameter.defaultValue)
        }
        return parameter.normalize(value) != parameter.defaultValue
    }

    /// Off `render.user-shader-opts`, so every shader that has it takes its own default.
    func reset(_ parameter: NodeParameter) {
        writeOption(parameter.name, nil)
    }

    /// The other imported shaders with a parameter of this name, which it sets too.
    func otherShaders(sharing parameter: String, with name: String) -> [String] {
        files.filter { $0.name != name && $0.parameters.contains { $0.name == parameter } }.map(\.name)
    }

    // MARK: Writing

    private func writeOption(_ name: String, _ value: PropertyValue?) {
        var options = options
        guard options[name] != value else { return }
        options[name] = value
        model.set(Self.optionsName, to: options.propertyValue)
    }

    private func write(_ names: [String]) {
        model.set(Self.name, to: names.propertyValue)
    }
}
