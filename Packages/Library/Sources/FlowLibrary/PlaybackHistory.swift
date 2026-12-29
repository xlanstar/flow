import FlowDiagnostics
public import FlowMedia
public import FlowPlayerAPI
public import FlowSettingsAPI
public import Foundation
import os

/// Remembers, for each file, where it stopped and the adjustments made while it played (docs/settings.md#playback-history),
/// only through `PlayerAPI`.
///
/// Opens its store on first use, off the main actor; only a file opened makes it. Saves when playback pauses, ends,
/// seeks, or moves to another file, and every 30 seconds while playing; never on the playback threads. When a file
/// starts loading, its remembered adjustments go to `applyOverrides` (`FlowPlayer.replaceFileOverrides`), empty for a
/// file without any.
///
/// ```swift
/// let history = PlaybackHistory(player: api, settings: settings) { player.replaceFileOverrides($0) }
/// let start = await history.start(for: url)
/// try await api.execute(.load, LoadRequest(url, start: start))
/// await history.flush()   // before quitting
/// ```
@MainActor
public final class PlaybackHistory {
    /// The adjustments a file remembers, as mpv's `watch-later-options`: savable, and about the file rather than the
    /// device or the app.
    static let rememberedProperties = [
        "playback.rate", "audio.volume", "audio.mute", "video.rotate", "video.brightness", "video.contrast",
        "video.saturation", "video.gamma", "sub.scale", "sub.pos",
    ]

    private let player: any PlayerAPI
    /// Tells an adjustment from going back to the setting.
    private let settings: (any UserSettings)?
    private let applyOverrides: @MainActor ([String: PropertyValue]) -> Void
    /// While playing, the position is saved at most this often.
    private let saveInterval: Duration
    private let storeURL: URL?
    private var opening: Task<LibraryStore?, Never>?
    private var tokens: [ObserverToken] = []

    /// The file playing; `nil` without media.
    private var current: Current?
    private struct Current {
        let path: String
        /// `fileLoaded` came: a load that failed leaves no record.
        var loaded = false
        var ended = false
        var overrides: [String: PropertyValue] = [:]
        var overridesChanged = false
    }

    /// The entry `start(for:)` read, for the load that follows it.
    private var prepared: PlaybackEntry?
    /// Set while `applyOverrides` runs: the changes it makes are no adjustments.
    private var applying = false
    private var position = MediaTime.zero
    private var duration: MediaTime?
    private var lastSave: ContinuousClock.Instant?
    /// Saves not yet written, the latest for each path and part.
    private var pending: [PendingKey: PlaybackChange] = [:]
    private struct PendingKey: Hashable {
        let path: String
        let isOverrides: Bool
    }

    private var writing: Task<Void, Never>?

    nonisolated static let log = FlowLog.logger(module: "FlowLibrary")

    /// - Parameters:
    ///   - settings: `settings.json`; an adjustment back to its value, or to the default, is forgotten.
    ///   - applyOverrides: Replaces the per-file overrides, `FlowPlayer.replaceFileOverrides`.
    public convenience init(
        player: any PlayerAPI,
        settings: (any UserSettings)?,
        applyOverrides: @escaping @MainActor ([String: PropertyValue]) -> Void
    ) {
        self.init(player: player, settings: settings, storeURL: LibraryStore.defaultURL, applyOverrides: applyOverrides)
    }

    /// - Parameter storeURL: `nil` keeps the store in memory.
    init(
        player: any PlayerAPI,
        settings: (any UserSettings)? = nil,
        storeURL: URL?,
        saveInterval: Duration = .seconds(30),
        applyOverrides: @escaping @MainActor ([String: PropertyValue]) -> Void = { _ in }
    ) {
        self.player = player
        self.settings = settings
        self.storeURL = storeURL
        self.saveInterval = saveInterval
        self.applyOverrides = applyOverrides
        observe()
    }

    // MARK: Resuming

    /// Where to start `url` (`LoadRequest.start`): where it stopped, unless that is near the start or the end
    /// (`ResumePolicy`); `nil` from the start. Keeps the file's adjustments for when it starts loading.
    public func start(for url: URL) async -> MediaTime? {
        let path = url.playbackPath
        // Reopening the file playing: its newest position is here, not in the store yet.
        if current?.path == path { save() }
        await waitForWrites()
        let entry = await entry(for: path) ?? PlaybackEntry(path: path)
        prepared = entry
        return entry.resumePosition
    }

    // MARK: Recent files

    /// The `limit` files played last, newest first, once the saves not yet written are; for the welcome window. Empty
    /// without a store, which it does not make: the first file opened does.
    public func recent(limit: Int) async -> [PlaybackEntry] {
        await waitForWrites()
        do {
            return try await existingStore()?.recent(limit: limit) ?? []
        } catch {
            Self.log.failure(.error, "reading the recent files", error)
            return []
        }
    }

    /// Forgets `path` (`playback.path`): its resume point and adjustments.
    public func forget(_ path: String) async {
        await forget(only: path)
    }

    /// Forgets every file.
    public func forgetAll() async {
        await forget(only: nil)
    }

    /// `path`, or every file if `nil`.
    private func forget(only path: String?) async {
        // Dropped rather than written and deleted; a write under way still lands, so delete after it.
        if let path {
            pending[PendingKey(path: path, isOverrides: false)] = nil
            pending[PendingKey(path: path, isOverrides: true)] = nil
        } else {
            pending.removeAll()
        }
        await waitForWrites()
        do {
            guard let store = await existingStore() else { return }
            if let path { try await store.delete(path) } else { try await store.deleteAll() }
        } catch {
            Self.log.error("forgetting \(path ?? "every file", privacy: .private): \(String(describing: error), privacy: .public)")
        }
    }

    /// Writes the file playing and every save not yet written; before quitting.
    public func flush() async {
        save()
        await waitForWrites()
    }

    func waitForWrites() async {
        await writing?.value
    }

    // MARK: Observing

    private func observe() {
        tokens = [
            // Before `playback.position` resets: the previous file's last position is still `position`.
            player.observe(.playbackPath) { [weak self] path in self?.pathChanged(to: path) },
            player.observe(.playbackPosition) { [weak self] position in self?.positionChanged(to: position) },
            player.observe(.playbackDuration) { [weak self] duration in
                if let duration { self?.duration = duration }
            },
            player.observe(.playbackState) { [weak self] state in self?.stateChanged(to: state) },
            player.onEvent { [weak self] event in self?.handle(event) },
        ] + Self.rememberedProperties.map { name in
            player.observe(property: name) { [weak self] value in self?.adjusted(name, to: value) }
        }
    }

    /// The engine sets the path before it builds the pipeline, so overrides applied here reach the first frame.
    private func pathChanged(to path: String?) {
        save()
        let entry = prepared?.path == path ? prepared : nil
        prepared = nil
        current = path.map { Current(path: $0, overrides: entry?.overrides ?? [:]) }
        position = .zero
        duration = nil
        lastSave = nil
        apply(entry?.overrides ?? [:])
        // Not opened through `start(for:)`, e.g. by MCP: the adjustments come late.
        if let path, entry == nil {
            Task { [weak self] in await self?.restoreOverrides(of: path) }
        }
    }

    private func restoreOverrides(of path: String) async {
        guard let stored = await entry(for: path)?.overrides, !stored.isEmpty, var current, current.path == path else { return }
        // Adjustments made meanwhile win.
        current.overrides = stored.merging(current.overrides) { $1 }
        self.current = current
        apply(current.overrides)
    }

    private func apply(_ overrides: [String: PropertyValue]) {
        applying = true
        defer { applying = false }
        applyOverrides(overrides)
    }

    /// An adjustment to a remembered property; one back to the setting, or the default, is forgotten.
    private func adjusted(_ name: String, to value: PropertyValue?) {
        guard !applying, var current, let value else { return }
        let base = settings?.value(ofSetting: name) ?? player.properties.first { $0.name == name }?.defaultValue.propertyValue
        let override = value == base ? nil : value
        guard current.overrides[name] != override else { return }
        current.overrides[name] = override
        current.overridesChanged = true
        self.current = current
        save()
    }

    private func positionChanged(to position: MediaTime) {
        guard current != nil else { return }
        self.position = position
        // Throttled: `playback.position` changes 4 times a second while playing.
        if player.value(of: .playbackState) == .playing, let lastSave, lastSave.duration(to: .now) >= saveInterval {
            save()
        }
    }

    private func stateChanged(to state: PlaybackState) {
        switch state {
        case .ended:
            current?.ended = true
            save()
        case .paused:
            save()
        case .loading, .playing, .seeking:
            current?.ended = false
        case .idle, .ready, .error:
            break
        }
    }

    private func handle(_ event: PlayerEvent) {
        switch event {
        case .fileLoaded:
            current?.loaded = true
        case .playbackRestart:
            // After loading or seeking.
            save()
        case .seek, .trackSwitched, .endFile:
            break
        }
    }

    // MARK: Saving

    /// Queues the position and changed adjustments of the file playing; writes run one at a time, so a burst of saves
    /// writes once.
    private func save() {
        guard var current, current.loaded else { return }
        lastSave = .now
        pending[PendingKey(path: current.path, isOverrides: false)] = .position(current.ended ? nil : position, duration: duration)
        if current.overridesChanged {
            pending[PendingKey(path: current.path, isOverrides: true)] = .overrides(current.overrides)
            current.overridesChanged = false
            self.current = current
        }
        guard writing == nil else { return }
        writing = Task { [weak self] in await self?.write() }
    }

    private func write() async {
        while let (key, change) = pending.first.map({ ($0.key, $0.value) }) {
            pending[key] = nil
            do {
                try await store()?.update(key.path, change)
            } catch {
                Self.log.error("saving \(key.path, privacy: .private): \(String(describing: error), privacy: .public)")
            }
        }
        writing = nil
    }

    private func entry(for path: String) async -> PlaybackEntry? {
        do {
            return try await store()?.entry(for: path)
        } catch {
            Self.log.error("reading \(path, privacy: .private): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The store if it is open or on disk, `nil` instead of making it; looked up off the main actor.
    private func existingStore() async -> LibraryStore? {
        if opening == nil, let url = storeURL, await !Self.fileExists(at: url) { return nil }
        return await store()
    }

    @concurrent
    private nonisolated static func fileExists(at url: URL) async -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    /// Opened on first use, off the main actor (PERF-02); `nil` if it cannot be, and the history stays off.
    func store() async -> LibraryStore? {
        if opening == nil {
            let url = storeURL
            opening = Task.detached(priority: .userInitiated) {
                do {
                    return try LibraryStore.open(at: url)
                } catch {
                    Self.log.failure(.fault, "cannot open the playback history", error)
                    return nil
                }
            }
        }
        return await opening?.value
    }
}
