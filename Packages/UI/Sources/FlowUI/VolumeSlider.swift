import FlowPlayerAPI
import SwiftUI

struct VolumeSlider: View {
    @Bindable var model: PlayerModel

    var body: some View {
        Slider(value: $model.volume, in: 0...100) {
            Text("Volume", bundle: #bundle)
        }
        .labelsHidden()
        .resetsOnDoubleClick(perform: reset)
        .frame(width: PlayerDesign.volumeSliderWidth)
        .accessibilityValue(Text((model.volume / 100).formatted(.percent.precision(.fractionLength(0)))))
        .help(model.hint(.flowUI("Volume"), changing: PropertyKey<Double>.audioVolume.name))
    }

    private func reset() {
        model.reset([PropertyKey<Double>.audioVolume.name])
    }
}
