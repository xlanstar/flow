import FlowPlayerAPI
import SwiftUI

/// The Audio page: volume, mute, and loudness normalization, written to settings.json. `audio.passthrough` is set only in
/// settings.json until it is verified on a receiver (PLAY-16).
struct AudioSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                SettingsSlider(
                    model: model, title: .flowUI("Volume"), name: PropertyKey<Double>.audioVolume.name, value: $model.volume,
                    range: 0...100, valueText: (model.volume / 100).formatted(.percent.precision(.fractionLength(0)))
                )
                Toggle(isOn: $model.isMuted) {
                    Text("Mute", bundle: #bundle)
                }
            } footer: {
                StartingValuesFooter()
            }
            Section {
                Toggle(isOn: $model.normalizesLoudness) {
                    Text("Normalize Loudness", bundle: #bundle)
                    Text("Brings quiet and loud videos to a similar level.", bundle: #bundle)
                }
            }
        }
    }
}
