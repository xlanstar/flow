import SwiftUI

/// The Interface page: what the player window shows, and the control bar's place.
struct InterfaceSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                Toggle(isOn: $model.keepsAspect) {
                    Text("Keep Video Aspect Ratio", bundle: #bundle)
                    Text("The window follows the video’s shape, also when rotated. Off, the video is centered with black bars.", bundle: #bundle)
                }
                Toggle(isOn: $model.showsStatistics) {
                    Text("Show Statistics", bundle: #bundle)
                }
                Toggle(isOn: $model.showsThumbnails) {
                    Text("Show Thumbnails on the Seek Bar", bundle: #bundle)
                }
            } header: {
                Text("Player Window", bundle: #bundle)
            }
        } unaffected: {
            // In the app's defaults, not settings.json.
            ControlBarSettingsSection()
        }
    }
}
