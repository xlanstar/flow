import Foundation
import MediaPlayer

/// `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`. Touches neither before the first media, so launching costs
/// nothing but loading the framework (PERF-02).
@MainActor
final class SystemNowPlayingCenter: NowPlayingCenter {
    var onCommand: (@MainActor (RemoteCommand) async -> Void)?
    private var commands: [MPRemoteCommand] = []
    /// Skip and position, which change the position.
    private var seekCommands: [MPRemoteCommand] = []

    func show(_ info: NowPlayingInfo?) {
        let center = MPNowPlayingInfoCenter.default()
        guard let info else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            setCommandsEnabled(false)
            return
        }
        if commands.isEmpty { registerCommands() }
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: info.rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: (info.isAudio ? MPNowPlayingInfoMediaType.audio : .video).rawValue,
        ]
        if let duration = info.duration { values[MPMediaItemPropertyPlaybackDuration] = duration }
        center.nowPlayingInfo = values
        // macOS does not infer it from the rate.
        center.playbackState = info.state == .playing ? .playing : .paused
        setCommandsEnabled(true)
        for command in seekCommands { command.isEnabled = info.isSeekable }
    }

    private func setCommandsEnabled(_ enabled: Bool) {
        for command in commands { command.isEnabled = enabled }
    }

    private func registerCommands() {
        let center = MPRemoteCommandCenter.shared()
        let interval = NowPlaying.skipInterval
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: interval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: interval)]
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .togglePlayPause }
        add(center.skipForwardCommand) { _ in .skip(interval) }
        add(center.skipBackwardCommand) { _ in .skip(-interval) }
        add(center.changePlaybackPositionCommand) { event in
            (event as? MPChangePlaybackPositionCommandEvent).map { .seek($0.positionTime) }
        }
        seekCommands = [center.skipForwardCommand, center.skipBackwardCommand, center.changePlaybackPositionCommand]
    }

    /// The handler may run off the main actor: it reads the event there and hops for the command.
    private func add(_ command: MPRemoteCommand, _ map: @escaping @Sendable (MPRemoteCommandEvent) -> RemoteCommand?) {
        command.addTarget { @Sendable [weak self] event in
            guard let remote = map(event) else { return .commandFailed }
            Task { @MainActor in await self?.onCommand?(remote) }
            return .success
        }
        commands.append(command)
    }
}
