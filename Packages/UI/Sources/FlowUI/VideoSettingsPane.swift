import FlowPlayerAPI
import SwiftUI

/// The Video page: rotation, color adjustments, scaling, tone mapping, dither, and video sync, written to settings.json.
struct VideoSettingsPane: View {
    @Bindable var model: SettingsModel

    var body: some View {
        SettingsFileForm(model: model) {
            Section {
                LabeledContent {
                    RotationPicker(degrees: $model.rotation)
                        .labelsHidden()
                } label: {
                    Text("Rotation", bundle: #bundle)
                    Text("Clockwise, on top of the video’s own rotation.", bundle: #bundle)
                }
            }
            ColorSettingsSection(model: model)
            scaling
            output
            Section {
                Picker(selection: $model.videoSync) {
                    ForEach(VideoSync.allCases, id: \.self) { RenderChoiceNames.sync($0).tag($0) }
                } label: {
                    Text("Video Sync", bundle: #bundle)
                    Text("Display Resample matches frames to the display’s refreshes when it can, changing the speed by up to 1%.", bundle: #bundle)
                }
            }
        }
    }

    private var scaling: some View {
        Section {
            Picker(selection: $model.scaler) {
                ForEach(model.scalerChoices, id: \.self) { RenderChoiceNames.scaler($0).tag($0) }
            } label: {
                Text("Scaler", bundle: #bundle)
            }
            Picker(selection: $model.scaleLight) {
                ForEach(ScaleLight.allCases, id: \.self) { RenderChoiceNames.light($0).tag($0) }
            } label: {
                Text("Scaling Light", bundle: #bundle)
            }
            .disabled(model.scaler == "bilinear")
            if model.offersSharpening {
                SettingsSlider(
                    model: model, title: .flowUI("Sharpen"), name: PropertyKey<Int>.renderSharpen.name, value: $model.sharpening,
                    range: 0...100, valueText: sharpeningText
                )
            }
        } header: {
            Text("Scaling", bundle: #bundle)
        }
    }

    private var output: some View {
        Section {
            Picker(selection: $model.toneMapper) {
                ForEach(model.toneMapperChoices, id: \.self) { RenderChoiceNames.toneMapper($0).tag($0) }
            } label: {
                Text("HDR Tone Mapping", bundle: #bundle)
                Text("Automatic leaves it to the system where it can.", bundle: #bundle)
            }
            Picker(selection: $model.ditherer) {
                ForEach(model.dithererChoices, id: \.self) { RenderChoiceNames.ditherer($0).tag($0) }
            } label: {
                Text("Dither", bundle: #bundle)
                Text("Hides banding where the display has fewer bits than the picture.", bundle: #bundle)
            }
        } header: {
            Text("Output", bundle: #bundle)
        }
    }

    private var sharpeningText: String {
        model.sharpening == 0 ? String(localized: "Off", bundle: #bundle) : model.sharpening.formatted(.number.precision(.fractionLength(0)))
    }
}
