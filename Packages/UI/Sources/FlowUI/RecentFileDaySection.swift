import SwiftUI

/// One day of the welcome window's recent files under its header: a click selects a row, a double-click opens it.
struct RecentFileDaySection: View {
    let day: RecentFileDay
    let selection: RecentFile.ID?
    /// The list has focus in the key window.
    let isEmphasized: Bool
    let open: (RecentFile) -> Void
    let select: (RecentFile) -> Void
    let remove: (RecentFile) -> Void
    let confirmClear: () -> Void

    var body: some View {
        Section {
            ForEach(day.files.enumerated(), id: \.element.id) { index, file in
                RecentFileRow(file: file, isSelected: selection == file.id, isEmphasized: isEmphasized, showsSeparator: showsSeparator(at: index))
                    .onTapGesture(count: 2) { open(file) }
                    // Outside the double-click, else a click selects only once that times out.
                    .simultaneousGesture(TapGesture().onEnded { select(file) })
                    .accessibilityAddTraits(.isButton)
                    .contextMenu { RecentFileMenu(file: file, remove: remove, confirmClear: confirmClear) }
                    .accessibilityAction { open(file) }
                    .accessibilityActions {
                        if file.canShowInFinder {
                            Button(action: file.showInFinder) {
                                Text("Show in Finder", bundle: #bundle)
                            }
                        }
                        Button {
                            remove(file)
                        } label: {
                            Text("Remove from Recently Played", bundle: #bundle)
                        }
                    }
            }
        } header: {
            day.title
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, PlayerDesign.rowSelectionOutset)
                .padding(.top, PlayerDesign.recentFileDayPadding)
                .padding(.bottom, PlayerDesign.recentFileRowPadding)
        }
    }

    /// Off for the day's first row and beside the selected one, which the highlight already sets apart.
    private func showsSeparator(at index: Int) -> Bool {
        index > 0 && selection != day.files[index].id && selection != day.files[index - 1].id
    }
}
