import FlowSettingsAPI
import SwiftUI

/// Confirms an install (docs/architecture/modules.md#installation): what the module is, where it came from, what it needs and
/// provides, and that it runs unchecked with Flow's permissions; a progress view while it is prepared, with the bytes
/// downloaded once the download reports them. Cancel and Escape stop the preparation or discard the module.
struct ModuleInstallSheet: View {
    let install: ModuleInstallModel
    /// A module's name by id, for its placement.
    let name: (String) -> String

    var body: some View {
        VStack(spacing: 0) {
            if install.phase != .idle {
                Form {
                    switch install.phase {
                    case .confirming(let module): details(module)
                    case .preparing(let progress): preparing(progress)
                    case .idle: EmptyView()
                    }
                }
                .formStyle(.grouped)
                buttons
            }
        }
        .frame(width: PlayerDesign.moduleInstallWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func preparing(_ progress: ModuleDownloadProgress?) -> some View {
        Section {
            LabeledContent {
                if let progress, let total = progress.total {
                    ProgressView(value: Double(min(progress.received, total)), total: Double(total))
                        .accessibilityLabel(Text("Download Progress", bundle: #bundle))
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            } label: {
                Text("Getting the module ready…", bundle: #bundle)
                if let progress {
                    Text(ModuleDescription.downloaded(progress))
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ module: PreparedModule) -> some View {
        let lists: [(label: LocalizedStringResource, values: [String])] = [
            (.flowUI("Requires"), module.requires),
            (.flowUI("Codecs"), module.codecs),
            (.flowUI("URL Schemes"), module.schemes),
            (.flowUI("Runtimes"), module.runtimes),
        ]
        Section {
            row(Text("Version", bundle: #bundle), ModuleDescription.version(module))
            row(Text("Source", bundle: #bundle), ModuleDescription.source(module.source))
            row(Text("ID", bundle: #bundle), module.id)
            ForEach(lists.filter { !$0.values.isEmpty }, id: \.label.key) { list in
                row(Text(list.label), list.values.joined(separator: ", "))
            }
            if let placement = ModuleDescription.placement(module.placement, name: name) {
                LabeledContent {
                    Text(placement)
                } label: {
                    Text("Order", bundle: #bundle)
                }
            }
        } header: {
            Text(ModuleDescription.title(module))
                .font(.headline)
        }
        Section {
            if module.replacesOtherSource {
                warning(Text("The installed version came from another source; this one replaces it.", bundle: #bundle))
            }
            if module.hasOtherSourceData {
                warning(Text("A module from another source left data in this module’s folder; this one will read it.", bundle: #bundle))
            }
            warning(Text(ModuleDescription.permissions))
        }
    }

    private func row(_ label: Text, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value)
                .textSelection(.enabled)
        } label: {
            label
        }
    }

    private func warning(_ text: Text) -> some View {
        Label {
            text
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityHidden(true)
        }
    }

    /// Cancel, and the install button once the module is ready.
    private var buttons: some View {
        HStack {
            Spacer()
            Button(role: .cancel, action: install.cancel) {
                Text("Cancel", bundle: #bundle)
            }
            .keyboardShortcut(.cancelAction)
            if case .confirming(let module) = install.phase {
                Button(action: install.install) {
                    Text(ModuleDescription.action(module.change))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding([.horizontal, .bottom])
    }
}
