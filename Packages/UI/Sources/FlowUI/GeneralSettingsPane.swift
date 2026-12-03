import FlowPlayerAPI
import FlowSettingsAPI
import SwiftUI

/// The General page: how playback starts, the language, and where settings.json is.
struct GeneralSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                Picker(selection: $model.rate) {
                    ForEach(model.rates, id: \.self) { rate in
                        Text(PlaybackRates.label(rate)).tag(rate)
                    }
                } label: {
                    Text("Playback Speed", bundle: #bundle)
                }
            } header: {
                Text("Playback", bundle: #bundle)
            } footer: {
                StartingValuesFooter()
            }
        } unaffected: {
            LanguageSettingsSection()
            // Not disabled with the rest: a broken file is fixed there.
            SettingsFileSection(url: model.settings.fileURL, title: .flowUI("Settings File"))
        }
    }
}
