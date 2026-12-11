import FlowDiagnostics
import FlowPlayerAPI
import FlowSettings
import FlowUserShaders
import Foundation
import os

/// Moves settings.json's `render.user-shaders` and `render.user-shader-opts`, which `render.display-nodes` replaced, into
/// it before the file is read (docs/settings.md#settingsjson): each name an entry of its file's node type, with the
/// options its `//!PARAM`s take. A file it cannot read or write is left as it was, to try again at the next launch.
enum UserShaderSettingsMigration {
    static let shadersKey = "render.user-shaders"
    static let optionsKey = "render.user-shader-opts"

    /// `shaders`: the module's storage, the imported files; `nil` moves no options.
    static func migrate(settingsDirectory: URL, shaders: URL?) {
        do {
            try SettingsFile.rewrite(in: settingsDirectory) { edits($0, shaders: shaders) }
        } catch {
            FlowLog.settings.publish(.error, "moving user shaders to render.display-nodes failed: \(error)")
        }
    }

    /// What `SettingsFile.rewrite` sets and removes for `values`, the settings.
    static func edits(_ values: [String: PropertyValue], shaders: URL?) -> [(key: String, value: PropertyValue?)] {
        guard values[shadersKey] != nil || values[optionsKey] != nil else { return [] }
        let displayNodes = PropertyKey<[PropertyObject]>.renderDisplayNodes.name
        var entries: [PropertyValue] = []
        switch values[displayNodes] {
        case nil: break
        case .array(let existing): entries = existing
        default:
            // Replacing it would lose what the user wrote; once it is a list, the next launch moves them.
            FlowLog.settings.publish(.error, "\(displayNodes) is not a list: user shaders stay in \(shadersKey)")
            return []
        }
        let options = values[optionsKey].flatMap(PropertyObject.init(propertyValue:)) ?? PropertyObject()
        var names: [String] = []
        if case .array(let listed) = values[shadersKey] {
            // As the old Property did: paths and repeats never ran.
            for case .string(let name) in listed where !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && !names.contains(name) {
                names.append(name)
            }
        }
        for name in names {
            var entry: PropertyObject = ["type": .string(UserShadersModule.nodeType(ofFile: name)), "bypass": .bool(false)]
            for (parameter, value) in arguments(of: name, options: options, shaders: shaders) {
                entry[parameter] = value
            }
            entries.append(.object(entry))
        }
        var edits: [(key: String, value: PropertyValue?)] = names.isEmpty ? [] : [(displayNodes, .array(entries))]
        edits += [(shadersKey, nil), (optionsKey, nil)]
        return edits
    }

    /// The options the `//!PARAM`s of the imported shader `name` take, an `ENUM` by its choice's name; none if it does
    /// not parse, since the options of other shaders would be its too, or if its node type takes none, e.g. for a
    /// `//!PARAM type`, which would replace the entry's own.
    private static func arguments(of name: String, options: PropertyObject, shaders: URL?) -> [(String, PropertyValue)] {
        guard !options.members.isEmpty, let shaders else { return [] }
        let shader: UserShader
        do {
            guard let language = UserShaderLanguage(fileExtension: (name as NSString).pathExtension) else {
                throw CocoaError(.fileReadUnknown)
            }
            shader = try UserShader(parsing: String(contentsOf: shaders.appending(path: name), encoding: .utf8), language: language)
        } catch {
            FlowLog.settings.publish(.error, "user shader \(name) does not parse: its entry takes no \(optionsKey)")
            return []
        }
        let taken = Set(UserShadersModule.parameters(of: shader, file: name).map(\.name))
        return shader.parameters.compactMap { parameter in
            guard taken.contains(parameter.name), let value = options[parameter.name] else { return nil }
            let number: Double? = switch value {
            case .int(let value): Double(value)
            case .double(let value): value
            default: nil
            }
            guard !parameter.choices.isEmpty else { return number.map { _ in (parameter.name, value) } }
            if case .string(let choice) = value, parameter.choices.contains(choice) { return (parameter.name, value) }
            // mpv takes an ENUM by index too; an entry, by name only.
            guard let index = number.flatMap({ Int(exactly: $0) }), parameter.choices.indices.contains(index) else { return nil }
            return (parameter.name, .string(parameter.choices[index]))
        }
    }
}
