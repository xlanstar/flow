import AppKit
import SwiftUI

/// A recent file below the latest: its name and where it resumes; faded once found missing. Selected, it highlights as a
/// list row does: in the accent color while the list has focus in the key window, else in gray.
struct RecentFileRow: View {
    let file: RecentFile
    let isSelected: Bool
    /// The list has focus in the key window.
    let isEmphasized: Bool
    /// Off for a day's first row and beside the selected one, which the highlight already sets apart.
    let showsSeparator: Bool

    var body: some View {
        let isProminent = isSelected && isEmphasized
        HStack(spacing: 12) {
            Text(file.url.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            RecentFileStatus(file: file)
        }
        .opacity(file.isMissing ? 0.5 : 1)
        .padding(.vertical, PlayerDesign.recentFileRowPadding)
        .padding(.horizontal, PlayerDesign.rowSelectionOutset)
        .foregroundStyle(isProminent ? Color.white : Color.primary)
        .environment(\.backgroundProminence, isProminent ? .increased : .standard)
        .background(highlight, in: .rect(cornerRadius: PlayerDesign.rowSelectionCornerRadius))
        .overlay(alignment: .top) {
            Divider()
                .padding(.horizontal, PlayerDesign.rowSelectionOutset)
                .opacity(showsSeparator ? 1 : 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var highlight: Color {
        guard isSelected else { return .clear }
        return Color(nsColor: isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor)
    }
}
