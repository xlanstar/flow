public import SwiftUI

/// Shows that a file dragged over the player plays once dropped. Put it over the drop destination:
///
/// ```swift
/// .overlay { DropHighlight(isTargeted: $isDropTargeted) }
/// .dropDestination(for: URL.self, action: drop) { isDropTargeted = $0 }
/// ```
public struct DropHighlight: View {
    /// A binding, not a value: only this view, not the player around it, builds again as a drag enters and leaves.
    @Binding private var isTargeted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(isTargeted: Binding<Bool>) {
        _isTargeted = isTargeted
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: PlayerDesign.dropHighlightCornerRadius)
        ZStack {
            if isTargeted {
                shape
                    .fill(.black.opacity(PlayerDesign.controlBarOpacity))
                    .strokeBorder(
                        .tint,
                        style: StrokeStyle(lineWidth: PlayerDesign.dropHighlightLineWidth, dash: PlayerDesign.dropHighlightDash)
                    )
                    .overlay {
                        Label {
                            Text("Drop to Play", bundle: #bundle)
                        } icon: {
                            Image(systemName: "play.fill")
                        }
                        .font(.title2)
                        .bold()
                    }
                    .padding(PlayerDesign.dropHighlightInset)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : PlayerDesign.fadeAnimation, value: isTargeted)
        // Over the video, which is always dark.
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
