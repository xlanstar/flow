import FlowPlayerAPI
import SwiftUI

struct PlayPauseButton: View {
    let model: PlayerModel
    private static let play = "play.fill"
    private static let pause = "pause.fill"

    var body: some View {
        Button(action: model.togglePause) {
            Label {
                Text(model.isPaused ? "Play" : "Pause", bundle: #bundle)
            } icon: {
                ZStack {
                    // Reserves the wider symbol so the time and seek bar keep their place when toggling.
                    Image(systemName: Self.play).hidden()
                    Image(systemName: Self.pause).hidden()
                    Image(systemName: model.isPaused ? Self.play : Self.pause)
                }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .font(.title2)
        .contentTransition(.symbolEffect(.replace))
        .help(model.hint(model.isPaused ? .flowUI("Play") : .flowUI("Pause"), changing: PropertyKey<Bool>.playbackPaused.name))
    }
}
