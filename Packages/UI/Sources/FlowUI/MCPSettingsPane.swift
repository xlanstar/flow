import SwiftUI

/// The MCP page: the server AI agents on this Mac use to control Flow (docs/mcp.md).
struct MCPSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                Toggle(isOn: $model.isMCPEnabled) {
                    Text("Enable MCP Server", bundle: #bundle)
                    Text("Lets AI agents on this Mac control Flow.", bundle: #bundle)
                }
                TextField(value: $model.mcpPort, format: .number.grouping(.never)) {
                    Text("Port", bundle: #bundle)
                }
            } footer: {
                // A URL, not translated.
                Text(verbatim: "http://127.0.0.1:\(model.mcpPort)/mcp")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}
