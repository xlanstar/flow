public import FlowController
import FlowDiagnostics
public import FlowPlayerAPI
public import FlowSettingsAPI
public import Foundation
public import Observation
import os
import Synchronization

/// `settings.json` and `input.conf` in `directory`, applied to a sink's user settings and bindings at `start()` and
/// whenever a file changes (docs/settings.md).
///
/// ```swift
/// let settings = SettingsFile(sink: controller)
/// settings.start()   // reads now, then watches
/// ```
@MainActor
@Observable
public final class SettingsFile: UserSettings {
    /// `~/.config/flow`.
    public nonisolated static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/flow", directoryHint: .isDirectory)
    }

    public let directory: URL
    /// Normalized values `settings.json` gives, last read.
    private var values: [String: PropertyValue] = [:]
    private var settingsIssues: [SettingsIssue] = []
    private var bindingsIssues: [SettingsIssue] = []
    @ObservationIgnored private let sink: any SettingsSink
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var lastRead: Snapshot?
    /// `settings.json` as last parsed, checked again as properties come and go.
    @ObservationIgnored private var settings: [Setting] = []
    /// The syntax error or read failure that keeps the previous settings.
    @ObservationIgnored private var fileIssue: SettingsIssue?
    @ObservationIgnored private var isLogPending = false
    /// Counts this object's writes; the watcher drops a read that may predate one.
    @ObservationIgnored private let writes = Atomic<Int>(0)

    nonisolated static let fileName = "settings.json"
    nonisolated static let bindingsFileName = "input.conf"

    public init(directory: URL = defaultDirectory, sink: any SettingsSink) {
        self.directory = directory
        self.sink = sink
    }

    public var fileURL: URL { directory.appending(path: Self.fileName) }
    public var bindingsURL: URL { directory.appending(path: Self.bindingsFileName) }
    public var issues: [SettingsIssue] { settingsIssues + bindingsIssues }
    /// Follows registrations: a module's savable properties come and go with it.
    public var properties: [PropertyDescriptor] { sink.properties.filter(\.isSavable) }

    public func value(ofSetting name: String) -> PropertyValue? {
        values[name]
    }

    public func set(setting name: String, to value: PropertyValue) throws(SettingsError) {
        guard let descriptor = properties.first(where: { $0.name == name }) else { throw .notSavable(name) }
        guard let normalized = descriptor.normalize(propertyValue: value), let literal = JSONCDocument.literal(normalized) else {
            throw .invalidValue(name)
        }
        let (text, document) = try currentSettings()
        let edited = document.setting(name, to: literal, in: text)
        try write(edited, to: fileURL)
        applySettings(text: edited)
    }

    public func update(list name: String, _ edit: ([PropertyObject]) -> [SettingsListEntry]?) throws(SettingsError) {
        guard let descriptor = properties.first(where: { $0.name == name }) else { throw .notSavable(name) }
        let (text, document) = try currentSettings()
        let list = document.values[name].map(PropertyValue.init) ?? .array([])
        // A list with an entry it does not take reads as none: an edit made of that would drop the others.
        guard descriptor.normalize(propertyValue: list) != nil, let current = [PropertyObject](propertyValue: list) else {
            throw .invalidValue(name)
        }
        guard let entries = edit(current) else { return applySettings(text: text) }
        guard let edited = document.settingList(name, to: entries, in: text) else { throw .invalidValue(name) }
        do {
            let value = try JSONCDocument(parsing: edited).values[name].map(PropertyValue.init) ?? .null
            guard descriptor.normalize(propertyValue: value) != nil else { throw SettingsError.invalidValue(name) }
        } catch let error as SettingsError {
            throw error
        } catch {
            // Not a precondition: a layout the editing gets wrong must not lose the file.
            FlowLog.settings.failure(.fault, "editing \(name) left \(Self.fileName) unparsable", error)
            throw .fileHasErrors(Self.fileName)
        }
        try write(edited, to: fileURL)
        applySettings(text: edited)
    }

    /// `settings.json` as it is now, parsed.
    private func currentSettings() throws(SettingsError) -> (text: String, document: JSONCDocument) {
        let text = try currentText(of: fileURL)
        do {
            return try (text, JSONCDocument(parsing: text))
        } catch {
            throw .fileHasErrors(Self.fileName)
        }
    }

    private func applySettings(text: String) {
        apply(Snapshot(settings: .text(text), bindings: lastRead?.bindings ?? Self.read(bindingsURL)))
    }

    public var defaultBindings: [InputBinding] { sink.defaultBindings }

    public func bind(_ key: KeyChord, to command: InputCommand) throws(SettingsError) {
        let line = "\(key) \(command)"
        // The command quotes its words as needed, but the key is written as is, e.g. `#` would start a comment; a line break
        // the quotes keep, e.g. U+2028, would split the line.
        guard InputBinding(parsing: line) == InputBinding(key, command), !line.contains(where: \.isNewline) else {
            throw .invalidBinding(line)
        }
        try editBindings { $0.binding(key, to: command) }
    }

    public func resetBinding(_ key: KeyChord) throws(SettingsError) {
        try editBindings { $0.removingBindings(of: key) }
    }

    private func editBindings(_ edit: (InputConfDocument) -> String) throws(SettingsError) {
        let edited = try edit(InputConfDocument(parsing: currentText(of: bindingsURL)))
        try write(edited, to: bindingsURL)
        apply(Snapshot(settings: lastRead?.settings ?? Self.read(fileURL), bindings: .text(edited)))
    }

    /// Read again: the file may have changed since the watcher last read it. `""` if it does not exist.
    private func currentText(of url: URL) throws(SettingsError) -> String {
        switch Self.read(url) {
        case .missing: ""
        case .text(let text): text
        case .unreadable: throw .fileHasErrors(url.lastPathComponent)
        }
    }

    private func write(_ text: String, to url: URL) throws(SettingsError) {
        try Self.write(text, to: url)
        writes.add(1, ordering: .releasing)
    }

    private nonisolated static func write(_ text: String, to url: URL) throws(SettingsError) {
        do {
            // Through a link to the file it names, e.g. into a dotfiles repository, so the link stays.
            try text.write(to: url.resolvingSymlinksInPath(), atomically: true, encoding: .utf8)
        } catch {
            throw .writeFailed(file: url.lastPathComponent, detail: (error as NSError).localizedFailureReason ?? error.localizedDescription)
        }
    }

    /// Edits `settings.json` in `directory` before a `SettingsFile` reads it, e.g. to move a setting a release renamed,
    /// keeping comments and the other members: `edit` takes its settings and returns those to set, or `nil` to remove,
    /// in order. Writes through a link to the file it names; does nothing without the file or an edit. Throws, leaving
    /// the file as it was, if it cannot be read or written, has a syntax error, an edit holds a value settings never
    /// hold, or an edit would leave it unparsable.
    public nonisolated static func rewrite(
        in directory: URL,
        _ edit: ([String: PropertyValue]) -> [(key: String, value: PropertyValue?)]
    ) throws(SettingsError) {
        let url = directory.appending(path: fileName)
        var text: String
        switch read(url) {
        case .missing: return
        case .unreadable: throw .fileHasErrors(fileName)
        case .text(let read): text = read
        }
        var document: JSONCDocument
        do {
            document = try JSONCDocument(parsing: text)
        } catch {
            throw .fileHasErrors(fileName)
        }
        let edits = edit(settings(in: document).reduce(into: [:]) { $0[$1.key] = $1.value })
        guard !edits.isEmpty else { return }
        for (key, value) in edits {
            if let value {
                guard let literal = JSONCDocument.literal(value) else { throw .invalidValue(key) }
                text = document.setting(key, to: literal, in: text)
            } else {
                text = document.removing(key, in: text)
            }
            do {
                document = try JSONCDocument(parsing: text)
            } catch {
                // Not a precondition: it runs at every launch, so a layout the editing gets wrong would crash each one.
                FlowLog.settings.failure(.fault, "editing \(key) left \(fileName) unparsable", error)
                throw .fileHasErrors(fileName)
            }
        }
        try write(text, to: url)
    }

    /// Applies the files now, then watches them; creates `directory` if missing, so a file created later is seen.
    public func start() {
        guard watcher == nil else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            let path = directory.path
            FlowLog.settings.failure(.error, "\(path)", error)
        }
        // Synchronous: the first file plays with the user's settings.
        apply(Self.read(settings: fileURL, bindings: bindingsURL))
        let watcher = FileWatcher(directory: directory, names: [Self.fileName, Self.bindingsFileName]) { [weak self] in
            guard let (snapshot, writes) = self?.readForWatcher() else { return }
            Task { @MainActor [weak self] in self?.applyRead(snapshot, writesBefore: writes) }
        }
        watcher.start()
        self.watcher = watcher
    }

    public func stop() {
        watcher?.stop()
        watcher = nil
    }

    /// Checks `settings.json` as last parsed against the properties registered now, e.g. after modules start or stop, so
    /// `issues` no longer lists a module's settings as unknown. Neither reads nor applies the file again: the sink gives
    /// a property registered later its setting.
    public func revalidate() {
        validate()
    }

    isolated deinit {
        watcher?.stop()
    }

    // MARK: Reading

    enum FileRead: Sendable, Equatable {
        case missing
        case text(String)
        case unreadable(String)
    }

    struct Snapshot: Sendable, Equatable {
        var settings: FileRead
        var bindings: FileRead
    }

    /// A `settings.json` member.
    private struct Setting {
        var key: String
        var value: PropertyValue
    }

    nonisolated static func read(settings: URL, bindings: URL) -> Snapshot {
        Snapshot(settings: read(settings), bindings: read(bindings))
    }

    nonisolated static func read(_ url: URL) -> FileRead {
        do {
            // Not repaired: a later edit would write the replacement characters over the user's bytes.
            guard let text = try String(validating: Data(contentsOf: url), as: UTF8.self) else { return .unreadable("not valid UTF-8") }
            return .text(text)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable((error as NSError).localizedFailureReason ?? error.localizedDescription)
        }
    }

    /// The files and the count of writes before reading them, off the main actor: a write counted later may be missing
    /// from the read.
    nonisolated func readForWatcher() -> (Snapshot, writes: Int) {
        let writes = writes.load(ordering: .acquiring)
        let snapshot = Self.read(
            settings: directory.appending(path: Self.fileName),
            bindings: directory.appending(path: Self.bindingsFileName)
        )
        return (snapshot, writes)
    }

    /// The watcher's read, unless this object wrote since: applied after the write, it would undo the write until the
    /// next read. The files are read again instead: if the main actor stalled between the write and its count, the
    /// write's own event, and an external edit right after it, may have led to this very read.
    func applyRead(_ snapshot: Snapshot, writesBefore count: Int) {
        guard writes.load(ordering: .relaxed) == count else {
            watcher?.readAgain()
            return
        }
        apply(snapshot)
    }

    private func apply(_ snapshot: Snapshot) {
        let previous = lastRead
        lastRead = snapshot
        if snapshot.settings != previous?.settings {
            applySettings(snapshot.settings)
            logSettingsIssuesLater()
        }
        if snapshot.bindings != previous?.bindings {
            applyBindings(snapshot.bindings)
            log(bindingsIssues)
        }
    }

    /// After the current main-actor job, so the log names no setting of a module that starts right after `start()`.
    private func logSettingsIssuesLater() {
        guard !isLogPending else { return }
        isLogPending = true
        Task { [weak self] in
            guard let self else { return }
            isLogPending = false
            log(settingsIssues)
        }
    }

    private func log(_ issues: [SettingsIssue]) {
        for issue in issues {
            FlowLog.settings.publish(.error, String(describing: issue))
        }
    }

    private func applySettings(_ read: FileRead) {
        switch read {
        case .missing:
            settings = []
            fileIssue = nil
        case .unreadable(let detail):
            fileIssue = .unreadable(file: Self.fileName, detail: detail)
        case .text(let text):
            do {
                settings = try Self.settings(in: JSONCDocument(parsing: text))
                fileIssue = nil
            } catch {
                fileIssue = .syntax(line: error.line, column: error.column, detail: error.detail)
            }
        }
        if fileIssue == nil {
            var values: [String: PropertyValue] = [:]
            for setting in settings {
                values[setting.key] = setting.value
            }
            // May start or stop modules (`modules.disabled`), which call `revalidate()`: `settings` is already current.
            sink.replaceUserSettings(values)
        }
        validate()
    }

    private func applyBindings(_ read: FileRead) {
        switch read {
        case .missing:
            bindingsIssues = []
            sink.replaceUserBindings("")
        case .unreadable(let detail):
            bindingsIssues = [.unreadable(file: Self.bindingsFileName, detail: detail)]
        case .text(let text):
            let invalid = sink.replaceUserBindings(text)
            bindingsIssues = invalid.isEmpty ? [] : [.invalidBindings(lines: invalid)]
        }
    }

    /// One per key in file order, with the value of its last occurrence, as JSON reads it.
    private nonisolated static func settings(in document: JSONCDocument) -> [Setting] {
        var settings: [Setting] = []
        for member in document.members {
            let value = PropertyValue(member.value)
            if let index = settings.firstIndex(where: { $0.key == member.key }) {
                settings[index].value = value
            } else {
                settings.append(Setting(key: member.key, value: value))
            }
        }
        return settings
    }

    /// `issues` and `values` from `settings` and the properties registered now; after a syntax error or read failure,
    /// the previous values stay.
    private func validate() {
        if let fileIssue {
            settingsIssues = [fileIssue]
            return
        }
        let properties = sink.properties
        var accepted: [String: PropertyValue] = [:]
        settingsIssues = settings.compactMap { setting in
            guard let descriptor = properties.first(where: { $0.name == setting.key }) else { return .unknownSetting(setting.key) }
            guard descriptor.isSavable else { return .notSavable(setting.key) }
            guard let value = descriptor.normalize(propertyValue: setting.value) else { return .invalidValue(setting.key) }
            accepted[setting.key] = value
            let parts = descriptor.invalidParts(of: setting.value)
            return parts.isEmpty ? nil : .invalidParts(setting.key, parts: parts)
        }
        values = accepted
    }
}

extension PropertyValue {
    /// As JSON reads it: a repeated key of an object counts once, with its last value.
    init(_ value: JSONCDocument.Value) {
        self = switch value {
        case .null: .null
        case .bool(let value): .bool(value)
        case .int(let value): .int(value)
        case .double(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let elements): .array(elements.map(PropertyValue.init))
        case .object(let members): .object(PropertyObject(members.map { ($0.key, PropertyValue($0.value)) }))
        }
    }
}
