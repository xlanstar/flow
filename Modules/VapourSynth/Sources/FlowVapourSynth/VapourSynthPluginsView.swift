import SwiftUI

/// The settings page's plugin list: read-only, and listed only when asked, as listing starts Python.
struct VapourSynthPluginsView: View {
    let plugins: VapourSynthPluginList
    let installation: VapourSynthInstallation
    let list: () -> Void

    var body: some View {
        Section {
            switch plugins {
            case .notListed:
                EmptyView()
            case .listing:
                LabeledContent {
                    ProgressView()
                        .controlSize(.small)
                } label: {
                    Text("Listing plugins…", bundle: #bundle)
                }
            case .listed(let plugins):
                ForEach(plugins) { plugin in
                    VapourSynthPluginRow(plugin: plugin)
                }
            case .failed(let reason):
                Label {
                    VStack(alignment: .leading) {
                        Text("Can’t list the plugins.", bundle: #bundle)
                        // English detail, as logged.
                        Text(verbatim: reason)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
            }
            Button(action: list) {
                Text("List Plugins", bundle: #bundle)
            }
            .disabled(plugins == .listing)
        } header: {
            Text("Plugins", bundle: #bundle)
        } footer: {
            VStack(alignment: .leading) {
                Text("VapourSynth loads the plugins in \(Text(verbatim: VapourSynthPlugin.folder(of: installation)).monospaced()).", bundle: #bundle)
                    .textSelection(.enabled)
                Text("Listing them starts VapourSynth, which stays loaded until Flow quits.", bundle: #bundle)
            }
            .foregroundStyle(.secondary)
        }
    }
}
