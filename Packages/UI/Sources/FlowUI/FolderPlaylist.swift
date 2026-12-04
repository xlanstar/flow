public import FlowPlayerAPI
public import Foundation
import UniformTypeIdentifiers

extension VocabularyRegistry {
    /// Registers `playlist-prev` and `playlist-next`: open the media file before or after `playback.path` in its folder,
    /// by name as Finder sorts; nothing past the first or last file, or for a network URL. Without media they throw
    /// `PlayerError(.notLoaded)`, as `play` and `pause`.
    ///
    /// - Parameter open: Opens a file as the user would, e.g. from its resume point.
    public func registerFolderPlaylist(player: any PlayerAPI, open: @escaping @MainActor (URL) -> Void) throws(RegistrationError) {
        let commands = [
            (CommandKey<Void>.playlistPrev, "Opens the media file before the current one in its folder.", false),
            (CommandKey<Void>.playlistNext, "Opens the media file after the current one in its folder.", true),
        ]
        for (command, summary, forward) in commands {
            try register(command, summary: summary) { [weak player] in
                guard let player else { return }
                guard let path = player.value(of: .playbackPath) else { throw PlayerError(.notLoaded) }
                guard path.hasPrefix("/") else { return }
                if let url = await FolderPlaylist.neighbor(of: URL(filePath: path), forward: forward) {
                    open(url)
                }
            }
        }
    }
}

/// The media files in a folder, in Finder's name order.
enum FolderPlaylist {
    /// The media file after (`forward`) or before `file` in its folder; `file` itself need not be media.
    // Off the main actor: the folder may be on a slow volume.
    @concurrent
    static func neighbor(of file: URL, forward: Bool) async -> URL? {
        let folder = file.deletingLastPathComponent()
        // Names only, one pass: only a name closer than the best so far is typed and, if media, stat'ed.
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else { return nil }
        let current = file.lastPathComponent
        // Finder's order: numbers by value, so `2` comes before `10`.
        let beyond: ComparisonResult = forward ? .orderedDescending : .orderedAscending
        var best: URL?
        for name in names where !name.hasPrefix(".") && name.localizedStandardCompare(current) == beyond {
            if let best, name.localizedStandardCompare(best.lastPathComponent) == beyond { continue }
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            // What File › Open… accepts; a folder named like a movie is not one.
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .audiovisualContent) == true,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            best = url
        }
        return best
    }
}
