import FlowPlayerAPI
import SwiftUI

struct ColorSettingsSection: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Section {
            AdjustmentSlider(
                title: .flowUI("Brightness"), value: $model.brightness, isAdjusted: model.isAdjusted(PropertyKey<Int>.videoBrightness.name),
                reset: { model.resetSlider(PropertyKey<Int>.videoBrightness.name) }
            )
            AdjustmentSlider(
                title: .flowUI("Contrast"), value: $model.contrast, isAdjusted: model.isAdjusted(PropertyKey<Int>.videoContrast.name),
                reset: { model.resetSlider(PropertyKey<Int>.videoContrast.name) }
            )
            AdjustmentSlider(
                title: .flowUI("Saturation"), value: $model.saturation, isAdjusted: model.isAdjusted(PropertyKey<Int>.videoSaturation.name),
                reset: { model.resetSlider(PropertyKey<Int>.videoSaturation.name) }
            )
            AdjustmentSlider(
                title: .flowUI("Gamma"), value: $model.gamma, isAdjusted: model.isAdjusted(PropertyKey<Int>.videoGamma.name),
                reset: { model.resetSlider(PropertyKey<Int>.videoGamma.name) }
            )
        } header: {
            Text("Color", bundle: #bundle)
        } footer: {
            Text("0 leaves the picture unchanged.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }
}
