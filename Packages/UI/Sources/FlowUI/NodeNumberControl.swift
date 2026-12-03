import FlowPlayerAPI
import SwiftUI

/// A `.number` node parameter: a slider, or a field for one without bounds (`NodeParameter.isUnbounded`), with its reset
/// button.
struct NodeNumberControl: View {
    let parameter: NodeParameter
    @Binding var value: Double
    let isAdjusted: Bool
    let reset: () -> Void

    var body: some View {
        if case .number(let range, _) = parameter.kind, !parameter.isUnbounded {
            AdjustmentSlider(
                title: parameter.title, value: $value, range: range, fractionLength: parameter.fractionLength,
                isAdjusted: isAdjusted, reset: reset
            )
        } else {
            AdjustmentRow(title: parameter.title, isAdjusted: isAdjusted, reset: reset) {
                // Written on Return or leaving the field.
                TextField(value: $value, format: .number) {
                    Text(parameter.title)
                }
                .multilineTextAlignment(.trailing)
            }
        }
    }
}
