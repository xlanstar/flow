import FlowDiagnostics
import FlowMedia
public import FlowPlayerAPI
import os

/// Shows the player in Now Playing and takes media keys and remote commands, only through `PlayerAPI`
/// (docs/architecture/player-api.md#platform-integration).
///
/// ```swift
/// let nowPlaying = NowPlaying(player: api)   // keep it for the app's lifetime
/// ```
@MainActor
public final class NowPlaying {
    /// Skip forward and back, in seconds.
    static let skipInterval = 10.0

    private let player: any PlayerAPI
    private let center: any NowPlayingCenter
    private var tokens: [ObserverToken] = []
    private var shown: NowPlayingInfo?

    public convenience init(player: any PlayerAPI) {
        self.init(player: player, center: SystemNowPlayingCenter())
    }

    init(player: any PlayerAPI, center: any NowPlayingCenter) {
        self.player = player
        self.center = center
        center.onCommand = { [weak self] in await self?.perform($0) }
        // `playback.position` only while not playing: the system advances the elapsed time by the rate, so playing needs
        // no updates until the state, rate, or position jumps (PERF-04); paused, it moves only by a seek or frame step.
        tokens = [
            player.observe(.playbackPath) { [weak self] _ in self?.update() },
            player.observe(.playbackState) { [weak self] _ in self?.update() },
            player.observe(.playbackDuration) { [weak self] _ in self?.update() },
            player.observe(.playbackSeekable) { [weak self] _ in self?.update() },
            player.observe(.playbackRate) { [weak self] _ in self?.update() },
            player.observe(.playbackTracks) { [weak self] _ in self?.update() },
            player.observe(.playbackPosition) { [weak self] _ in
                guard let self, player.value(of: .playbackState) != .playing else { return }
                update()
            },
            // Pausing during a seek changes no state until it lands.
            player.observe(.playbackPaused) { [weak self] _ in
                guard let self, player.value(of: .playbackState) == .seeking else { return }
                update()
            },
            player.onEvent { [weak self] event in
                switch event {
                case .seek, .playbackRestart: self?.update()
                case .fileLoaded, .trackSwitched, .endFile: break
                }
            },
        ]
        update()
    }

    private func update() {
        // A seek that resumes playback stays playing and updates once it lands, with its position. Shown paused
        // meanwhile, MediaRemoteUIService and WindowServer work for seconds and frames after the seek come late.
        if player.value(of: .playbackState) == .seeking, !player.value(of: .playbackPaused) { return }
        let info = NowPlayingInfo(player)
        guard info != shown else { return }
        shown = info
        center.show(info)
    }

    /// Failures (e.g. without media) are logged, not shown.
    func perform(_ command: RemoteCommand) async {
        do {
            switch command {
            case .play: try await player.execute(.play)
            case .pause: try await player.execute(.pause)
            case .togglePlayPause: try await player.execute(player.value(of: .playbackPaused) ? .play : .pause)
            case .skip(let seconds): try await player.execute(.seek, SeekRequest(by: MediaTime(seconds: seconds)))
            case .seek(let seconds): try await player.execute(.seek, SeekRequest(to: MediaTime(seconds: seconds)))
            }
        } catch {
            PlayerModel.log.failure(.error, "remote \(String(describing: command)) failed", error)
        }
    }
}

/// Where `NowPlaying` shows its info and takes commands from; the system's, or a test double.
@MainActor
protocol NowPlayingCenter: AnyObject {
    var onCommand: (@MainActor (RemoteCommand) async -> Void)? { get set }
    /// `nil`: nothing playing, commands off.
    func show(_ info: NowPlayingInfo?)
}
