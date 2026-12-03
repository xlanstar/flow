import SwiftUI

/// Title capsule in the title bar, around the window buttons and the title, styled like the control bar; fades with it.
struct PlayerHeader: View {
    let model: PlayerModel
    /// Title bar height; the capsule is centered within it.
    let height: Double
    /// Whether the window buttons sit in the header; in full screen they belong to the system's menu bar reveal.
    let hasWindowButtons: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let solid = reduceTransparency || contrast == .increased
        let inset = PlayerDesign.headerInset
        Text(model.title)
            .font(.headline)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.leading, hasWindowButtons ? PlayerDesign.headerTitleInset - inset : PlayerDesign.headerPadding)
            .padding(.trailing, PlayerDesign.headerPadding)
            .frame(height: max(height - 2 * inset, 0))
            // Solid tint instead of a material, for the same reason as the control bar.
            .background(.black.opacity(solid ? 1 : PlayerDesign.controlBarOpacity), in: .capsule)
            .padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
