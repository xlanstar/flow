import SwiftUI

/// The language Flow shows, with a way to System Settings, where a Mac sets an app's language (docs/settings.md#language).
struct LanguageSettingsSection: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.locale) private var locale

    var body: some View {
        Section {
            LabeledContent {
                Button(action: openLanguageSettings) {
                    Text("Open Language & Region…", bundle: #bundle)
                }
            } label: {
                Text("Language", bundle: #bundle)
                Text(verbatim: languageName)
            }
        } footer: {
            Text(
                "Flow follows the system’s preferred languages, or English if none is supported. Add Flow under Applications to change only its language.",
                bundle: #bundle
            )
            .foregroundStyle(.secondary)
        }
    }

    /// The localization Flow picked, named in the current language.
    private var languageName: String {
        let code = Bundle.module.preferredLocalizations.first ?? "en"
        return locale.localizedString(forIdentifier: code) ?? code
    }

    private func openLanguageSettings() {
        openURL(Self.languageSettingsURL)
    }

    private static let languageSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!
}
