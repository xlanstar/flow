import SwiftUI

/// The welcome window's files played last: the latest above, Return resumes it; the others by the day each was played,
/// where a click or arrow keys select one, Return or a double-click opens it, Delete removes it, and Escape goes back to
/// the latest.
///
/// A lazy stack that selects and takes keys itself rather than `List`, which hosts each row in its own `NSTableView`
/// cell and takes about 2 MB more, then and after a file opens.
struct RecentFilesList: View {
    let files: [RecentFile]
    let open: (RecentFile) -> Void
    let remove: (RecentFile) -> Void
    let clear: () -> Void
    /// None at first: the latest file, not a row, is what Return opens.
    @State private var selection: RecentFile.ID?
    @State private var isConfirmingClear = false
    @FocusState private var isFocused: Bool
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let days = RecentFileDay.group(Array(files.dropFirst()), now: .now, calendar: .autoupdatingCurrent)
        VStack(spacing: 0) {
            if let latest = files.first {
                RecentFileHero(file: latest, isDefault: selection == nil, open: open)
                    .contextMenu { RecentFileMenu(file: latest, remove: remove, confirmClear: confirmClear) }
                    .padding(.horizontal)
            }
            if !days.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(days) { day in
                                Section {
                                    ForEach(day.files) { file in
                                        RecentFileRow(
                                            file: file,
                                            isSelected: selection == file.id,
                                            isEmphasized: isFocused && appearsActive,
                                            showsSeparator: showsSeparator(above: file, in: day)
                                        )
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
                        }
                        .padding([.horizontal, .bottom])
                    }
                    .onChange(of: selection) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .focusable(interactions: .edit)
                .focused($isFocused)
                // A list shows its focus by the selection's color, not a ring.
                .focusEffectDisabled()
                .onMoveCommand(perform: move)
                .onKeyPress(.return, action: openSelection)
                .onDeleteCommand(perform: removeSelection)
                .onExitCommand { selection = nil }
                .contextMenu { RecentFileMenu(file: nil, remove: remove, confirmClear: confirmClear) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Recently Played", bundle: #bundle))
                .onAppear { isFocused = true }
            }
        }
        .confirmationDialog(Text("Clear Recently Played?", bundle: #bundle), isPresented: $isConfirmingClear) {
            Button(role: .destructive, action: clear) {
                Text("Clear", bundle: #bundle)
            }
        } message: {
            Text("Flow forgets where each file stopped and its adjustments.", bundle: #bundle)
        }
        .onChange(of: rowIDs) { old, new in selection = RecentFileSelection.kept(selection, from: old, to: new) }
    }

    /// Newest first, so the days keep the rows in this order.
    private var rowIDs: [RecentFile.ID] {
        files.dropFirst().map(\.id)
    }

    private var selectedFile: RecentFile? {
        files.dropFirst().first { $0.id == selection }
    }

    private func showsSeparator(above file: RecentFile, in day: RecentFileDay) -> Bool {
        guard let index = day.files.firstIndex(where: { $0.id == file.id }), index > 0 else { return false }
        return selection != file.id && selection != day.files[index - 1].id
    }

    private func select(_ file: RecentFile) {
        selection = file.id
        isFocused = true
    }

    private func move(_ direction: MoveCommandDirection) {
        switch direction {
        case .down: selection = RecentFileSelection.next(after: selection, in: rowIDs)
        case .up: selection = RecentFileSelection.previous(before: selection, in: rowIDs)
        default: break
        }
    }

    private func openSelection() -> KeyPress.Result {
        guard let selectedFile else { return .ignored }
        open(selectedFile)
        return .handled
    }

    private func removeSelection() {
        if let selectedFile { remove(selectedFile) }
    }

    private func confirmClear() {
        isConfirmingClear = true
    }
}
