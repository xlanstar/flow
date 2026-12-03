import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation

/// Engine stand-in: a real `PlayerController` whose command handlers publish like `PlayerSession`.
@MainActor
final class StubEngine {
    let player = PlayerController()
    private(set) var loads: [LoadRequest] = []

    init() {
        player.register(.load) { [unowned self] request in
            loads.append(request)
            // `PlayerSession.replaceMedia`: the path first, then the position resets.
            player.publish(.playbackPaused, request.paused)
            player.publish(.playbackPath, request.url.playbackPath)
            player.publish(.playbackPosition, .zero)
            player.publish(.playbackDuration, nil)
            player.publish(.playbackState, .loading)
            player.publish(.playbackDuration, MediaTime(seconds: 100))
            player.publish(.playbackPosition, request.start ?? .zero)
            player.publish(.playbackState, .ready)
            player.emit(.fileLoaded(request.url))
            if !request.paused { player.publish(.playbackState, .playing) }
            player.emit(.playbackRestart)
        }
        player.register(.seek) { [unowned self] request in
            guard case .absolute(let target) = request.target else { return }
            player.publish(.playbackState, .seeking)
            player.publish(.playbackPosition, target)
            player.emit(.seek(target))
            player.publish(.playbackState, player.value(of: .playbackPaused) ? .paused : .playing)
            player.emit(.playbackRestart)
        }
        player.register(.pause) { [unowned self] in
            try player.set(.playbackPaused, to: true)
            player.publish(.playbackState, .paused)
        }
        player.register(.stop) { [unowned self] in
            player.publish(.playbackPath, nil)
            player.publish(.playbackPosition, .zero)
            player.publish(.playbackDuration, nil)
            player.publish(.playbackState, .idle)
            player.emit(.endFile(.stopped))
        }
    }

    /// Playing reached `seconds`.
    func play(to seconds: Double) {
        player.publish(.playbackPosition, MediaTime(seconds: seconds))
    }

    func reachEnd() {
        player.publish(.playbackPosition, MediaTime(seconds: 100))
        player.publish(.playbackState, .ended)
        player.publish(.playbackPaused, true)
        player.emit(.endFile(.endOfFile))
    }
}
