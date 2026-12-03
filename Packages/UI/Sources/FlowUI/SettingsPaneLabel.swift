import FlowModuleUI
import SwiftUI

/// A sidebar row of the settings window: a white symbol on a colored square, as in System Settings, and the title; while
/// searching, the settings found on the page under it.
struct SettingsPaneLabel: View {
    let pane: SettingsPane
    let catalog: (any ModuleViewCatalog)?
    var matches: [String] = []

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                pane.title(in: catalog)
                if !matches.isEmpty {
                    Text(verbatim: matches.formatted(.list(type: .and, width: .narrow)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        } icon: {
            Image(systemName: pane.systemImage)
                .imageScale(.small)
                .foregroundStyle(.white)
                .frame(width: PlayerDesign.settingsIconSize, height: PlayerDesign.settingsIconSize)
                .background(pane.tint.gradient, in: .rect(cornerRadius: PlayerDesign.settingsIconCornerRadius))
        }
    }
}
