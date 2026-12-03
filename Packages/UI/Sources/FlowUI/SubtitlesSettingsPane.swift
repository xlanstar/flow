import FlowPlayerAPI
import SwiftUI

/// The Subtitles page: the size and position subtitles start with, written to settings.json.
struct SubtitlesSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                SettingsSlider(
                    model: model, title: .flowUI("Size"), name: PropertyKey<Double>.subScale.name, value: $model.subtitleScale,
                    range: 0.5...2, valueText: model.subtitleScale.formatted(.percent.precision(.fractionLength(0)))
                )
                // 100 is where the subtitles were authored, at the bottom.
                SettingsSlider(
                    model: model, title: .flowUI("Position"), name: PropertyKey<Int>.subPos.name, value: $model.subtitlePosition,
                    range: 0...100, valueText: model.subtitlePosition.formatted(.number.precision(.fractionLength(0)))
                )
            } footer: {
                VStack(alignment: .leading) {
                    StartingValuesFooter()
                    Text("The track and delay are picked for each video, in the adjustments panel.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
