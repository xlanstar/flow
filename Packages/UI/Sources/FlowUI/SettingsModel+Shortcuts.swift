import FlowDiagnostics
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation
import os

// The Shortcuts page (UI-07): input.conf through `UserSettings` (docs/settings.md#inputconf).
extension SettingsModel {
    /// Problems in input.conf, for the Shortcuts page.
    var bindingsIssues: [SettingsIssue] {
        settings.issues.filter(isBindingsIssue)
    }

    /// Problems in settings.json, for the General page.
    var settingsFileIssues: [SettingsIssue] {
        settings.issues.filter { !isBindingsIssue($0) }
    }

    /// input.conf can be read; lines that do not parse stay as they are.
    var canEditBindings: Bool {
        !bindingsIssues.contains { if case .unreadable = $0 { true } else { false } }
    }

    func bind(_ key: KeyChord, to command: InputCommand) {
        do {
            try settings.bind(key, to: command)
        } catch {
            Self.log.failure(.error, "bind \(key.description) failed", error)
            errorMessage = String(localized: error.message)
        }
    }

    /// Back to the default binding, or none for a key the defaults do not bind.
    func resetBinding(_ key: KeyChord) {
        do {
            try settings.resetBinding(key)
        } catch {
            Self.log.failure(.error, "reset \(key.description) failed", error)
            errorMessage = String(localized: error.message)
        }
    }

    /// Removes a default binding with `KEY ignore`; an added one goes from input.conf.
    func remove(_ shortcut: Shortcut) {
        if shortcut.origin == .added {
            resetBinding(shortcut.key)
        } else {
            bind(shortcut.key, to: .ignore)
        }
    }

    private func isBindingsIssue(_ issue: SettingsIssue) -> Bool {
        switch issue {
        case .invalidBindings: true
        case .unreadable(let file, _): file == settings.bindingsURL.lastPathComponent
        default: false
        }
    }
}
