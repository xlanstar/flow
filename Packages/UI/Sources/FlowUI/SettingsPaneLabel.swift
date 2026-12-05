import FlowModuleUI
import SwiftUI

/// A sidebar row of the settings window: a plain gray symbol and the title; while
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
                // Not the sidebar's accent tint: the symbols stay monochrome.
                .foregroundStyle(.secondary)
                // Symbols differ in width; the titles line up.
                .frame(width: PlayerDesign.settingsIconWidth)
        }
    }
}
