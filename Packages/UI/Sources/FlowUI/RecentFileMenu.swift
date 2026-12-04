import AppKit
import SwiftUI

/// The menu of a recent file, or of the list's empty space without `file`.
struct RecentFileMenu: View {
    let file: RecentFile?
    let remove: (RecentFile) -> Void
    let confirmClear: () -> Void

    var body: some View {
        if let file {
            Button(action: file.showInFinder) {
                Text("Show in Finder", bundle: #bundle)
            }
            .disabled(!file.canShowInFinder)
            Button {
                remove(file)
            } label: {
                Text("Remove from Recently Played", bundle: #bundle)
            }
            Divider()
        }
        Button(action: confirmClear) {
            Text("Clear Recently Played…", bundle: #bundle)
        }
    }
}

extension RecentFile {
    var canShowInFinder: Bool {
        url.isFileURL && !isMissing
    }

    @MainActor func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
