import FlowPlayerAPI
import SwiftUI

/// A color adjustment of the adjustments panel, written to the player at once.
struct ColorAdjustmentRow: View {
    let model: PlayerModel
    let key: PropertyKey<Int>
    let title: LocalizedStringResource

    var body: some View {
        AdjustmentSlider(
            title: title,
            value: Binding { model.adjustment(key) } set: { model.setAdjustment(key, to: $0) },
            isAdjusted: model.isAdjusted([key.name]),
            reset: reset
        )
    }

    private func reset() {
        model.reset([key.name])
    }
}
