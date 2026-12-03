import SwiftUI

/// Sets one adjustment back to its default. Shown only while it differs, in space kept for it, so the row does not shift.
struct AdjustmentResetButton: View {
    let title: LocalizedStringResource
    let isAdjusted: Bool
    let action: () -> Void

    var body: some View {
        let label = Text("Reset \(String(localized: title))", bundle: #bundle)
        Button(action: action) {
            Label {
                label
            } icon: {
                Image(systemName: "arrow.counterclockwise")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(label)
        .opacity(isAdjusted ? 1 : 0)
        .disabled(!isAdjusted)
        .accessibilityHidden(!isAdjusted)
    }
}
