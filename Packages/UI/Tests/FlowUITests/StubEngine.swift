@testable import FlowUI
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation

/// Engine stand-in: a real `PlayerController` whose command handlers record calls and publish like `PlayerSession`.
@MainActor
final class StubEngine {
    let player = PlayerController(vocabulary: .flowUI)
    private(set) var seeks: [SeekRequest] = []
    /// Resolved and clamped seek targets.
    private(set) var targets: [MediaTime] = []
    private(set) var commands: [String] = []
    private(set) var frameSteps: [FrameStepRequest] = []
    var loadError: (any Error)?

    init(duration: MediaTime? = MediaTime(seconds: 100), isSeekable: Bool = true) {
        player.register(.load) { [unowned self] request in
            let url = request.url
            commands.append("load")
            if let loadError { throw loadError }
            player.publish(.playbackPaused, request.paused)
            player.publish(.playbackPath, url.path(percentEncoded: false))
            player.publish(.playbackDuration, duration)
            player.publish(.playbackSeekable, isSeekable)
            player.publish(.playbackPosition, .zero)
            player.publish(.playbackState, .ready)
            player.emit(.fileLoaded(url))
        }
        player.register(.seek) { [unowned self] request in
            guard isSeekable else { throw PlayerError(.notSeekable) }
            seeks.append(request)
            // Like `PlayerSession`: relative to the position, clamped to the media.
            var target = switch request.target {
            case .absolute(let time): time
            case .relative(let offset): player.value(of: .playbackPosition) + offset
            }
            target = max(target, .zero)
            if let duration = player.value(of: .playbackDuration) { target = min(target, duration) }
            targets.append(target)
            player.publish(.playbackPosition, target)
            player.emit(.seek(target))
        }
        player.register(.play) { [unowned self] in
            commands.append("play")
            try player.set(.playbackPaused, to: false)
        }
        player.register(.pause) { [unowned self] in
            commands.append("pause")
            try player.set(.playbackPaused, to: true)
        }
        player.register(.frameStep) { [unowned self] request in
            frameSteps.append(request)
            try player.set(.playbackPaused, to: true)
        }
    }

    /// Unloads like `PlayerSession`: properties first, then the event.
    func stop() {
        player.publish(.playbackPath, nil)
        player.publish(.playbackSeekable, false)
        player.publish(.playbackState, .idle)
        player.emit(.endFile(.stopped))
    }

    func fail(_ error: PlayerError) {
        player.publish(.playbackPath, nil)
        player.publish(.playbackError, error)
        player.publish(.playbackState, .error)
        player.emit(.endFile(.error(error)))
    }

    /// A model with media loaded and playing.
    func loadedModel(hideDelay: Duration = .seconds(60)) async -> PlayerModel {
        let model = PlayerModel(player: player, hideDelay: hideDelay)
        await model.open(URL(filePath: "/tmp/clip.mp4"))
        return model
    }
}

/// Lets main-actor tasks started by the model run; everything here is synchronous on the main actor.
@MainActor
func settle() async {
    for _ in 0..<20 {
        await Task.yield()
    }
}
