import SwiftUI

/// A slider of the settings window for the setting `name`: its value under the title, and a reset button shown while it
/// differs from the default; double-clicking resets it too.
struct SettingsSlider: View {
    let model: SettingsModel
    let title: LocalizedStringResource
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let valueText: String

    var body: some View {
        AdjustmentRow(title: title, value: valueText, isAdjusted: model.isAdjusted(name), reset: reset) {
            // No `step`: macOS draws a tick mark per step, a line under the track; the model rounds instead.
            Slider(value: $value, in: range) {
                Text(title)
            }
            .accessibilityValue(Text(valueText))
            .resetsOnDoubleClick(perform: reset)
        }
    }

    private func reset() {
        model.resetSlider(name)
    }
}
