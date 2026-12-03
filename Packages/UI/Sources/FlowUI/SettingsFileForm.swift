import SwiftUI

/// A settings page that edits settings.json: the file's problems first, then `content`, disabled while the file cannot be
/// edited, then `unaffected`, which does not edit it.
struct SettingsFileForm<Content: View, Unaffected: View>: View {
    let model: SettingsModel
    @ViewBuilder let content: Content
    @ViewBuilder let unaffected: Unaffected

    var body: some View {
        Form {
            if !model.settingsFileIssues.isEmpty {
                SettingsIssuesSection(issues: model.settingsFileIssues)
            }
            Group {
                content
            }
            .disabled(!model.canEdit)
            unaffected
        }
        .formStyle(.grouped)
    }
}

extension SettingsFileForm where Unaffected == EmptyView {
    init(model: SettingsModel, @ViewBuilder content: () -> Content) {
        self.init(model: model, content: content) { EmptyView() }
    }
}
