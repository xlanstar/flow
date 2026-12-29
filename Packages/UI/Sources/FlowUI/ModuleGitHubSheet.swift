import SwiftUI

/// Add › Install from GitHub…: asks for the URL of a module on GitHub.
struct ModuleGitHubSheet: View {
    /// Takes the URL; called before the sheet is dismissed.
    let submit: (URL) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(text: $text, prompt: Text(verbatim: "https://github.com/owner/repo")) {
                        Text("GitHub URL", bundle: #bundle)
                    }
                    .onSubmit(install)
                } header: {
                    Text("Install from GitHub", bundle: #bundle)
                } footer: {
                    Text("A repository, a release, a module’s folder, or a .flowmodule download.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text("Cancel", bundle: #bundle)
                }
                .keyboardShortcut(.cancelAction)
                Button(action: install) {
                    Text("Install", bundle: #bundle)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(url == nil)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: PlayerDesign.openURLWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Any https URL: the installer tells what it takes.
    private var url: URL? {
        URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    private func install() {
        guard let url else { return }
        submit(url)
        dismiss()
    }
}
