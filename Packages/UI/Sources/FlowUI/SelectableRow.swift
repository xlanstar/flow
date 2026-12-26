import SwiftUI

/// A Processing row that a click, or Space or Return while it has the focus, selects, for − and Delete. Expandable,
/// selecting it shows its content under it, as the chevron does; with nothing to show it has no chevron, which would
/// open nothing, and highlights instead, lined up with the `DisclosureGroup` rows around it.
struct SelectableRow<Label: View, Content: View>: View {
    @Binding var isSelected: Bool
    let isExpandable: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isExpandable {
            DisclosureGroup(isExpanded: $isSelected, content: content) {
                // A grouped form's disclosure label is not clickable on its own.
                selectable(label())
            }
        } else {
            selectable(
                label()
                    .padding(.leading, PlayerDesign.disclosureIndicatorInset)
                    .padding(.trailing, PlayerDesign.disclosureTrailingInset)
            )
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: PlayerDesign.rowSelectionCornerRadius)
                        .fill(.tint.quinary)
                        .padding(-PlayerDesign.rowSelectionOutset)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private func selectable(_ label: some View) -> some View {
        label
            .contentShape(.rect)
            .onTapGesture(perform: toggle)
            .focusable()
            .onKeyPress(keys: [.space, .return]) { _ in
                toggle()
                return .handled
            }
            .accessibilityAddTraits(.isButton)
    }

    private func toggle() {
        withAnimation(reduceMotion || !isExpandable ? nil : .default) { isSelected.toggle() }
    }
}
