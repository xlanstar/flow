import SwiftUI

/// A color adjustment, -100...100, or another number in `range`, with its value beside the title and a reset button.
/// `value` rounds to `fractionLength` decimals when set.
struct AdjustmentSlider: View {
    let title: LocalizedStringResource
    @Binding var value: Double
    var range: ClosedRange<Double> = -100...100
    /// Decimals shown.
    var fractionLength = 0
    let isAdjusted: Bool
    let reset: () -> Void

    var body: some View {
        AdjustmentRow(title: title, value: valueText, isAdjusted: isAdjusted, reset: reset) {
            // No `step`: macOS draws a tick mark per step, a line under the track; the setter rounds instead.
            Slider(value: $value, in: range) {
                Text(title)
            }
            .accessibilityValue(Text(valueText))
            .resetsOnDoubleClick(perform: reset)
        }
    }

    /// Signed where the range is, as an adjustment either way.
    private var valueText: String {
        value.formatted(
            .number
                .sign(strategy: range.lowerBound < 0 ? .always(includingZero: false) : .automatic)
                .precision(.fractionLength(fractionLength))
        )
    }
}
