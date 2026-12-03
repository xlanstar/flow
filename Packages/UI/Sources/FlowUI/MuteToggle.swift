import FlowPlayerAPI
import SwiftUI

struct MuteToggle: View {
    @Bindable var model: PlayerModel
    private static let muted = "speaker.slash.fill"
    private static let unmuted = "speaker.wave.3.fill"

    var body: some View {
        Toggle(isOn: $model.isMuted) {
            Label {
                Text("Mute", bundle: #bundle)
            } icon: {
                ZStack {
                    // Reserves the wider symbol so the seek bar keeps its length when muting.
                    Image(systemName: Self.unmuted).hidden()
                    Image(systemName: Self.muted).hidden()
                    Image(systemName: model.isMuted ? Self.muted : Self.unmuted, variableValue: model.volume / 100)
                }
            }
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .contentTransition(.symbolEffect(.replace))
        .help(model.hint(.flowUI("Mute"), changing: PropertyKey<Bool>.audioMute.name))
    }
}
