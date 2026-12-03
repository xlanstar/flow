import FlowPlayerAPI
import SwiftUI

/// The scaler, the light it works in, and sharpening (`render.scale`, `render.scale-light`, `render.sharpen`); written at
/// once, so the picture follows.
struct ScalingSection: View {
    @Bindable var model: PlayerModel

    var body: some View {
        Section {
            AdjustmentRow(model: model, title: .flowUI("Scaler"), names: [PropertyKey<String>.renderScale.name]) {
                Picker(selection: $model.scaler) {
                    ForEach(model.scalerChoices, id: \.self) { choice in
                        RenderChoiceNames.scaler(choice).tag(choice)
                    }
                } label: {
                    Text("Scaler", bundle: #bundle)
                }
            }
            AdjustmentRow(model: model, title: .flowUI("Scaling Light"), names: [PropertyKey<ScaleLight>.renderScaleLight.name]) {
                Picker(selection: $model.scaleLight) {
                    ForEach(ScaleLight.allCases, id: \.self) { light in
                        RenderChoiceNames.light(light).tag(light)
                    }
                } label: {
                    Text("Scaling Light", bundle: #bundle)
                }
                .disabled(model.scaler == "bilinear")
            }
            if model.offersSharpening {
                AdjustmentRow(model: model, title: .flowUI("Sharpen"), value: sharpeningText, names: [PropertyKey<Int>.renderSharpen.name]) {
                    // No `step`: macOS draws a tick mark per step, a line under the track; the setter rounds instead.
                    Slider(value: $model.sharpening, in: 0...100) {
                        Text("Sharpen", bundle: #bundle)
                    }
                    .accessibilityValue(Text(sharpeningText))
                    .resetsOnDoubleClick { model.reset([PropertyKey<Int>.renderSharpen.name]) }
                }
            }
        } header: {
            Text("Scaling", bundle: #bundle)
        }
    }

    private var sharpeningText: String {
        model.sharpening == 0 ? String(localized: "Off", bundle: #bundle) : model.sharpening.formatted(.number.precision(.fractionLength(0)))
    }
}
