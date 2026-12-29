import FlowDiagnostics
public import FlowMedia
public import FlowPlayerAPI
public import Foundation
public import Observation
import os

/// Projects player properties for SwiftUI and turns UI input into Commands and Properties (docs/architecture/player-api.md).
///
/// Property projections read `player` directly, so a view redraws only when a property it shows changes.
///
/// ```swift
/// let model = PlayerModel(player: controller)
/// PlayerView(model: model) { videoView }
/// ```
@MainActor
@Observable
public final class PlayerModel {
    @ObservationIgnored public let player: any PlayerAPI
    /// Last load or playback failure, from its `PlayerError` (`alertMessage(for:)`); set to `nil` to dismiss.
    public var errorMessage: String?
    /// Seek bar value while the user drags or adjusts it; overrides `playback.position`.
    public internal(set) var scrubPosition: MediaTime?
    public internal(set) var isScrubbing = false
    /// Control bar and pointer shown.
    public internal(set) var controlsVisible = true
    /// Pointer over the control bar keeps it shown.
    public var isHoveringControls = false
    /// The user is dragging the control bar to a new place.
    public var isMovingControlBar = false
    /// Set while VoiceOver runs: the controls never hide.
    public var keepsControlsVisible = false
    /// The adjustments panel is open: the controls stay shown.
    var isShowingAdjustments = false
    /// `true` from the first `playbackRestart` on, or once `runControlBarFallback` gives up waiting. The control bar is
    /// built only then: its AppKit controls take about 40 ms on the main thread, which would delay the first frame
    /// (PERF-02).
    var controlBarReady = false

    @ObservationIgnored let hideDelay: Duration
    @ObservationIgnored var lastActivity = ContinuousClock.now
    @ObservationIgnored private var lastShownPosition = MediaTime.zero
    @ObservationIgnored private var eventToken: ObserverToken?
    // Seek bar drag: at most one keyframe preview in flight; the newest target waits for `playbackRestart`.
    @ObservationIgnored var previewInFlight = false
    @ObservationIgnored var queuedPreview: MediaTime?
    @ObservationIgnored var scrubSerial = 0
    @ObservationIgnored private var openSerial = 0

    static let log = FlowLog.logger(module: "FlowUI")

    /// - Parameter hideDelay: Pointer inactivity before the controls hide during playback.
    public init(player: any PlayerAPI, hideDelay: Duration = PlayerDesign.controlsHideDelay) {
        self.player = player
        self.hideDelay = hideDelay
        eventToken = player.onEvent { [weak self] event in self?.handle(event) }
    }

    // MARK: Properties

    /// Media is loading or loaded: `playback.path` is set (docs/properties.md#playback).
    public var hasMedia: Bool { player.value(of: .playbackPath) != nil }
    /// Alert binding for `errorMessage`.
    public var isShowingError: Bool {
        get { errorMessage != nil }
        set { if !newValue { errorMessage = nil } }
    }

    public var title: String {
        player.value(of: .playbackPath).map(Self.title(of:)) ?? "Flow"
    }

    /// The name to show for a `playback.path`: a file's or URL's last path component, without the query; a URL's host
    /// if it has no path.
    static func title(of path: String) -> String {
        guard !path.hasPrefix("/"), let url = URL(string: path), url.scheme != nil else { return URL(filePath: path).lastPathComponent }
        let name = url.lastPathComponent
        return name.isEmpty || name == "/" ? url.host(percentEncoded: false) ?? path : name
    }
    public var isPaused: Bool { player.value(of: .playbackPaused) }
    public var duration: MediaTime? { player.value(of: .playbackDuration) }
    /// `playback.seekable`: the seek bar and seek commands need it.
    public var isSeekable: Bool { player.value(of: .playbackSeekable) }

    /// Position for the seek bar and time label.
    public var shownPosition: MediaTime {
        if let scrubPosition { return scrubPosition }
        // Why: reading `playback.position` subscribes the reader to every update; while the controls are hidden
        // the cached value avoids any SwiftUI work during playback.
        guard controlsVisible else { return lastShownPosition }
        lastShownPosition = player.value(of: .playbackPosition)
        return lastShownPosition
    }

    /// Percent, 0...100.
    public var volume: Double {
        get { player.value(of: .audioVolume) }
        set { set(.audioVolume, to: newValue) }
    }

    public var isMuted: Bool {
        get { player.value(of: .audioMute) }
        set { set(.audioMute, to: newValue) }
    }

    /// The statistics OSD is shown (`window.statistics`).
    public var showsStatistics: Bool {
        get { player.value(of: .windowStatistics) }
        set { set(.windowStatistics, to: newValue) }
    }

    public var rate: Double {
        get { player.value(of: .playbackRate) }
        set { set(.playbackRate, to: newValue) }
    }

    /// Speed menu presets: the `steps` of `playback.rate`.
    public var ratePresets: [Double] {
        let descriptor = player.properties.first { $0.name == PropertyKey<Double>.playbackRate.name }
        return descriptor?.steps.compactMap { Double(propertyValue: $0) } ?? []
    }

    // MARK: Transport

    /// Opens `url` and plays it; the current media stays if `url` cannot be opened.
    public func open(_ url: URL) async {
        await open(LoadRequest(url))
    }

    /// Opens `request.url` as `request` says, e.g. from a resume point; the current media stays if it cannot be opened.
    public func open(_ request: LoadRequest) async {
        let url = request.url
        openSerial += 1
        let serial = openSerial
        errorMessage = nil
        do {
            try await player.execute(.load, request)
        } catch is CancellationError {
            // A newer load replaced this one.
        } catch {
            guard serial == openSerial else { return }
            Self.log.failure(.error, "load \(url.lastPathComponent) failed", error)
            errorMessage = Self.alertMessage(for: error)
        }
    }

    public func togglePause() {
        guard hasMedia else { return }
        send(isPaused ? .play : .pause)
    }

    func clamped(_ time: MediaTime) -> MediaTime {
        var result = max(time, .zero)
        if let duration { result = min(result, duration) }
        return result
    }

    func set<Value>(_ key: PropertyKey<Value>, to value: Value) {
        do {
            try player.set(key, to: value)
        } catch {
            Self.log.failure(.error, "set \(key.name) failed", error)
        }
    }

    func send(_ command: CommandKey<Void>) {
        Task { await execute(command, ()) }
    }

    /// Commands fail only without media or an engine; logged, not shown.
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async {
        do {
            try await player.execute(command, arguments)
        } catch {
            Self.log.failure(.error, "\(command.name) failed", error)
        }
    }

    /// Key bindings, through the `PlayerAPI.execute(_:)` that flow -c and MCP use; failures are logged, not shown.
    func execute(_ command: InputCommand) async {
        do {
            try await player.execute(command)
        } catch {
            Self.log.publish(.error, "\(command.description) failed: \(failureMessage(for: error))")
        }
    }

    /// What the error alert says: the code's sentence, then the reason in the system's words if one is known (e.g. a
    /// server not found). The English detail is only logged (docs/architecture/player-api.md#errors).
    static func alertMessage(for error: any Error) -> String {
        let reason = (error as? any LocalizedError)?.failureReason
        return [error.localizedDescription, reason].compactMap(\.self).joined(separator: "\n")
    }

    // MARK: Events

    private func handle(_ event: PlayerEvent) {
        switch event {
        case .fileLoaded:
            errorMessage = nil
            resetScrub()
            noteActivity()
        case .playbackRestart:
            // Written only on change: every seek ends in `playbackRestart`.
            if !controlBarReady { controlBarReady = true }
            previewDidFinish()
        case .seek, .trackSwitched:
            break
        case .endFile(.endOfFile):
            // The last frame stays (keep-open); show where playback stopped.
            noteActivity()
        case .endFile(.stopped):
            resetScrub()
            isShowingAdjustments = false
        case .endFile(.error(let error)):
            errorMessage = Self.alertMessage(for: error)
            resetScrub()
            isShowingAdjustments = false
        }
    }
}
