public import FlowPlayerAPI
public import Foundation

/// The user's settings files (docs/settings.md): `settings.json`, values of savable properties, and `input.conf`, key
/// bindings over the defaults. Read at launch and again whenever a file changes.
///
/// Reads participate in Observation tracking, so SwiftUI views update when a file changes.
@MainActor
public protocol UserSettings: AnyObject {
    /// `settings.json`.
    var fileURL: URL { get }
    /// `input.conf`, next to `settings.json`.
    var bindingsURL: URL { get }
    /// What the last read found wrong, in file order; empty if the files read cleanly. The parts that read cleanly
    /// apply; after a syntax error the previous values stay.
    var issues: [SettingsIssue] { get }
    /// What `settings.json` can hold: the savable properties, in catalog order.
    var properties: [PropertyDescriptor] { get }
    /// The normalized value `settings.json` gives the property; `nil` if it gives none or an invalid one.
    func value(ofSetting name: String) -> PropertyValue?
    /// Writes `value`, normalized, to `settings.json` and applies it, keeping the file's comments and order: replaces
    /// the key's value, or adds the key after the last one.
    func set(setting name: String, to value: PropertyValue) throws(SettingsError)
    /// Changes a list of objects, e.g. `render.display-nodes`, and applies it: `edit` takes the entries `settings.json`
    /// holds now, as written, which may be newer than `value(ofSetting:)`, and returns those to write, or `nil` to only
    /// apply the file. What an entry kept does not change stays as written, invalid values and comments included. Throws
    /// `invalidValue`, writing nothing, if the file holds a value the setting does not take.
    func update(list name: String, _ edit: ([PropertyObject]) -> [SettingsListEntry]?) throws(SettingsError)
    /// What `input.conf` goes over: the built-in bindings, then the frontend's and the modules'. `PlayerAPI.bindings`
    /// is these with `input.conf` applied.
    var defaultBindings: [InputBinding] { get }
    /// Writes `KEY command` to `input.conf` and applies it, keeping the file's comments and order: replaces the command
    /// of the key's last line, or adds a line at the end. `InputCommand("ignore")` removes a default binding.
    func bind(_ key: KeyChord, to command: InputCommand) throws(SettingsError)
    /// Removes every `input.conf` line for `key` and applies the file, so the key's default binding, if any, is back.
    func resetBinding(_ key: KeyChord) throws(SettingsError)
}

/// Why `UserSettings` did not write a file.
public enum SettingsError: Error, Sendable, Hashable {
    /// Not a savable property.
    case notSavable(String)
    case invalidValue(String)
    /// Not a line input.conf can hold, e.g. with the key `#`, which starts a comment.
    case invalidBinding(String)
    /// The file, e.g. `settings.json`, has a syntax error or cannot be read; fix it first.
    case fileHasErrors(String)
    /// English detail.
    case writeFailed(file: String, detail: String)

    /// For users, in the app's language.
    public var message: LocalizedStringResource {
        switch self {
        case .notSavable(let name): .flowSettingsAPI("“\(name)” can’t be set in settings.")
        case .invalidValue(let name): .flowSettingsAPI("The value for “\(name)” is invalid.")
        case .invalidBinding(let line): .flowSettingsAPI("“\(line)” isn’t a key binding.")
        case .fileHasErrors(let file): .flowSettingsAPI("Fix the errors in \(file) first.")
        case .writeFailed(let file, let detail): .flowSettingsAPI("\(file) can’t be saved: \(detail)")
        }
    }
}

/// A problem in the user's settings files.
public enum SettingsIssue: Sendable, Hashable {
    /// `settings.json` does not parse; 1-based position, English detail.
    case syntax(line: Int, column: Int, detail: String)
    /// A file exists but cannot be read; English detail.
    case unreadable(file: String, detail: String)
    /// A key that names no property.
    case unknownSetting(String)
    /// A property settings cannot hold: read-only or not savable.
    case notSavable(String)
    case invalidValue(String)
    /// Parts of a setting's value that take their defaults, e.g. `[0].strength` of `render.frame-nodes`; the rest applies.
    case invalidParts(String, parts: [String])
    /// 1-based numbers of input.conf lines that do not parse; the other lines apply.
    case invalidBindings(lines: [Int])

    /// For users, in the app's language.
    public var message: LocalizedStringResource {
        switch self {
        case .syntax(let line, let column, let detail):
            .flowSettingsAPI("settings.json, line \(line), column \(column): \(detail)")
        case .unreadable(let file, let detail):
            .flowSettingsAPI("\(file) can’t be read: \(detail)")
        case .unknownSetting(let name):
            .flowSettingsAPI("settings.json: “\(name)” isn’t a setting.")
        case .notSavable(let name):
            .flowSettingsAPI("settings.json: “\(name)” can’t be set in settings.")
        case .invalidValue(let name):
            .flowSettingsAPI("settings.json: the value of “\(name)” is invalid.")
        case .invalidParts(let name, let parts):
            .flowSettingsAPI("settings.json: invalid values in “\(name)” use their defaults: \(parts.joined(separator: ", "))")
        case .invalidBindings(let lines):
            .flowSettingsAPI("input.conf: lines that aren’t key bindings: \(lines.map(String.init).joined(separator: ", "))")
        }
    }
}

extension LocalizedStringResource {
    /// A string from FlowSettingsAPI's String Catalog. One initializer call for every message: each inlined one costs
    /// about 80 bytes.
    static func flowSettingsAPI(_ key: String.LocalizationValue) -> Self {
        LocalizedStringResource(key, bundle: #bundle)
    }
}
