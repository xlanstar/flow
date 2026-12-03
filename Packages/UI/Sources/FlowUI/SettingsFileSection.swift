import AppKit
import Foundation
import SwiftUI

/// Where a settings file is, with a button to show it.
struct SettingsFileSection: View {
    let url: URL
    let title: LocalizedStringResource

    var body: some View {
        Section {
            LabeledContent {
                Button {
                    showInFinder()
                } label: {
                    Text("Show in Finder", bundle: #bundle)
                }
            } label: {
                Text(title)
                Text(verbatim: displayPath)
                    .textSelection(.enabled)
            }
        } footer: {
            Text("Edits here and in other editors both go to this file; comments and order stay.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }

    /// Selects the file in Finder, or opens its folder while the file does not exist yet.
    private func showInFinder() {
        let workspace = NSWorkspace.shared
        let directory = url.deletingLastPathComponent().path(percentEncoded: false)
        if !workspace.selectFile(url.path(percentEncoded: false), inFileViewerRootedAtPath: "") {
            workspace.selectFile(nil, inFileViewerRootedAtPath: directory)
        }
    }

    /// With `~` for the home folder.
    private var displayPath: String {
        let path = url.path(percentEncoded: false)
        var home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        if home.hasSuffix("/") { home.removeLast() }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
