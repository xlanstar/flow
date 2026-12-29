import SwiftUI

/// Atop the Modules page while a module waits for a restart: removed or updated modules take a fresh process
/// (docs/architecture/modules.md#external-modules).
struct RestartSection: View {
    let restart: @MainActor () -> Void

    var body: some View {
        Section {
            LabeledContent {
                Button(action: restart) {
                    Text("Restart", bundle: #bundle)
                }
                .buttonStyle(.borderedProminent)
            } label: {
                Label {
                    Text("Restart Required", bundle: #bundle)
                    Text("Modules removed or updated while Flow is open take effect after it restarts.", bundle: #bundle)
                } icon: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}
