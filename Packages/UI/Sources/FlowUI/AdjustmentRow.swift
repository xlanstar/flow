import SwiftUI

/// A row of the adjustments panel or the Video settings page: title and value, the control, and a reset button.
struct AdjustmentRow<Control: View>: View {
    let title: LocalizedStringResource
    let value: String?
    let isAdjusted: Bool
    let reset: () -> Void
    let control: Control

    /// - Parameters:
    ///   - value: Shown under the title.
    ///   - isAdjusted: Shows the reset button.
    ///   - control: Its label is hidden; the row's title shows instead.
    init(
        title: LocalizedStringResource,
        value: String? = nil,
        isAdjusted: Bool,
        reset: @escaping () -> Void,
        @ViewBuilder control: () -> Control
    ) {
        self.title = title
        self.value = value
        self.isAdjusted = isAdjusted
        self.reset = reset
        self.control = control()
    }

    /// A row for the player properties `names`; resets them to their defaults.
    init(
        model: PlayerModel,
        title: LocalizedStringResource,
        value: String? = nil,
        names: [String],
        @ViewBuilder control: () -> Control
    ) {
        self.init(title: title, value: value, isAdjusted: model.isAdjusted(names), reset: { model.reset(names) }, control: control)
    }

    var body: some View {
        LabeledContent {
            HStack {
                control
                    .labelsHidden()
                AdjustmentResetButton(title: title, isAdjusted: isAdjusted, action: reset)
            }
        } label: {
            Text(title)
            if let value {
                Text(value)
            }
        }
    }
}
