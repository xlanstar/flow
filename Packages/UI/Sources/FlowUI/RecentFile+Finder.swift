import AppKit

extension RecentFile {
    /// A local file not known to be missing.
    var canShowInFinder: Bool {
        url.isFileURL && !isMissing
    }

    @MainActor func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
