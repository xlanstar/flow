import SwiftUI

/// The hooks a node runs at, as tags; nothing without any.
struct HookTags: View {
    let hooks: [String]

    var body: some View {
        if !hooks.isEmpty {
            HStack {
                // Hook names are not translated.
                ForEach(hooks, id: \.self) { hook in
                    Text(verbatim: hook)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 4)
                        .background(.quaternary, in: .capsule)
                }
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Hooks: \(hooks.formatted(.list(type: .and)))", bundle: #bundle))
        }
    }
}
