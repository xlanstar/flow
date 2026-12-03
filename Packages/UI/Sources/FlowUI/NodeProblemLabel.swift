import SwiftUI

/// Why playback bypassed or left out a node, after a warning symbol VoiceOver reads too, so the problem is not told by
/// the symbol alone.
struct NodeProblemLabel: View {
    let text: Text

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        Label {
            text
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
                .accessibilityLabel(Text("Warning", bundle: #bundle))
        }
        .font(.caption)
    }
}
