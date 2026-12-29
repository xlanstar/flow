import SwiftUI

/// The Modules page's search: `searchable` belongs to the settings window's sidebar.
struct ModuleSearchField: View {
    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(text: $text, prompt: Text("Search Modules", bundle: #bundle)) {
                Text("Search Modules", bundle: #bundle)
            }
            .labelsHidden()
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onExitCommand(perform: clear)
            if !text.isEmpty {
                Button(action: clear) {
                    Label {
                        Text("Clear Search", bundle: #bundle)
                    } icon: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: .capsule)
        .overlay {
            // The plain style draws no focus ring.
            if isFocused {
                Capsule().strokeBorder(.tint, lineWidth: 2)
            }
        }
    }

    private func clear() {
        text = ""
    }
}
