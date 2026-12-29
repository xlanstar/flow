import SwiftUI

/// The Modules page's check for newer releases of the modules installed from GitHub or Community Modules.
struct ModuleUpdatesSection: View {
    let install: ModuleInstallModel

    var body: some View {
        Section {
            LabeledContent {
                if install.isCheckingForUpdates {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button(action: install.checkForUpdates) {
                        Text("Check for Updates", bundle: #bundle)
                    }
                }
            } label: {
                Text("Updates", bundle: #bundle)
                status
            }
        }
    }

    private var status: Text {
        switch install.updates?.count {
        case nil: Text("Of the modules installed from GitHub or Community Modules.", bundle: #bundle)
        case 0: Text("All modules are up to date.", bundle: #bundle)
        case let count?: Text("Updates available: \(count)", bundle: #bundle)
        }
    }
}
