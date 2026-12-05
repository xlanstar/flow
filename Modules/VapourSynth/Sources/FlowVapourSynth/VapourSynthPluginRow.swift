import SwiftUI

/// A plugin: its name and version, what scripts call it by, and the file it came from.
struct VapourSynthPluginRow: View {
    let plugin: VapourSynthPlugin

    var body: some View {
        LabeledContent {
            Text(verbatim: plugin.version)
        } label: {
            VStack(alignment: .leading) {
                Text(verbatim: plugin.name)
                Text(verbatim: "core.\(plugin.namespace) · \(plugin.identifier)")
                    .foregroundStyle(.secondary)
                if plugin.path.isEmpty {
                    Text("Built in", bundle: #bundle)
                        .foregroundStyle(.secondary)
                } else {
                    Text(verbatim: plugin.path)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }
}
