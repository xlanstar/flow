import FlowPlayerAPI
import SwiftUI

/// Opens and closes the adjustments panel; the last control of the control bar.
struct AdjustmentsButton: View {
    let model: PlayerModel

    var body: some View {
        Button {
            model.isShowingAdjustments.toggle()
        } label: {
            Label {
                Text("Adjustments", bundle: #bundle)
            } icon: {
                Image(systemName: "slider.horizontal.3")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(model.isShowingAdjustments ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .accessibilityAddTraits(model.isShowingAdjustments ? .isSelected : [])
        .help(Text("Adjustments", bundle: #bundle))
    }
}

/// Rotation, color, scaling, and subtitle adjustments with their values (UI-04), at the player's trailing edge. Writes the properties at
/// once, so the picture follows the sliders.
struct AdjustmentsPanel: View {
    @Bindable var model: PlayerModel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 0) {
            header
            form
        }
        .frame(width: PlayerDesign.adjustmentsWidth)
        // Solid tint instead of a material, as behind the control bar.
        .background(
            .black.opacity(reduceTransparency ? 1 : PlayerDesign.controlBarOpacity),
            in: .rect(cornerRadius: PlayerDesign.controlBarCornerRadius)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Adjustments", bundle: #bundle))
    }

    private var header: some View {
        HStack {
            Text("Adjustments", bundle: #bundle)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Label {
                    Text("Close", bundle: #bundle)
                } icon: {
                    Image(systemName: "xmark.circle.fill")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            // A key equivalent, so Esc closes the panel wherever the focus is, even on the video.
            .keyboardShortcut(.cancelAction)
            .help(Text("Close", bundle: #bundle))
        }
        .padding(.horizontal, PlayerDesign.adjustmentsHeaderInset)
        .padding(.top, PlayerDesign.adjustmentsHeaderPadding)
    }

    private var form: some View {
        Form {
            Section {
                AdjustmentRow(model: model, title: .flowUI("Rotation"), names: [PropertyKey<Int>.videoRotate.name]) {
                    RotationPicker(degrees: $model.rotation)
                }
                ColorAdjustmentRow(model: model, key: .videoBrightness, title: .flowUI("Brightness"))
                ColorAdjustmentRow(model: model, key: .videoContrast, title: .flowUI("Contrast"))
                ColorAdjustmentRow(model: model, key: .videoSaturation, title: .flowUI("Saturation"))
                ColorAdjustmentRow(model: model, key: .videoGamma, title: .flowUI("Gamma"))
            } header: {
                Text("Video", bundle: #bundle)
            }
            .disabled(!model.hasVideo)
            ScalingSection(model: model)
                .disabled(!model.hasVideo)
            Section {
                SubtitleTrackPicker(model: model)
                Group {
                    AdjustmentRow(model: model, title: .flowUI("Delay"), value: delayText, names: [PropertyKey<Double>.subDelay.name]) {
                        Stepper(value: $model.subtitleDelay, in: -3600...3600, step: 0.1) {
                            Text("Delay", bundle: #bundle)
                        }
                        .accessibilityValue(Text(delayText))
                    }
                    AdjustmentRow(model: model, title: .flowUI("Size"), value: scaleText, names: [PropertyKey<Double>.subScale.name]) {
                        // No `step`: macOS draws a tick mark per step, a line under the track; the setter rounds instead.
                        Slider(value: $model.subtitleScale, in: 0.5...2) {
                            Text("Size", bundle: #bundle)
                        }
                        .accessibilityValue(Text(scaleText))
                        .resetsOnDoubleClick { model.reset([PropertyKey<Double>.subScale.name]) }
                    }
                    AdjustmentRow(model: model, title: .flowUI("Position"), value: positionText, names: [PropertyKey<Int>.subPos.name]) {
                        Slider(value: $model.subtitlePosition, in: 0...100) {
                            Text("Position", bundle: #bundle)
                        }
                        .accessibilityValue(Text(positionText))
                        .resetsOnDoubleClick { model.reset([PropertyKey<Int>.subPos.name]) }
                    }
                }
                .disabled(model.subtitleTrack == nil)
            } header: {
                Text("Subtitles", bundle: #bundle)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func close() {
        model.isShowingAdjustments = false
    }

    private var delayText: String {
        let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))
        return Measurement(value: model.subtitleDelay, unit: UnitDuration.seconds)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: number))
    }

    private var scaleText: String {
        model.subtitleScale.formatted(.percent.precision(.fractionLength(0)))
    }

    /// 100 is where the subtitles were authored, at the bottom.
    private var positionText: String {
        model.subtitlePosition.formatted(.number.precision(.fractionLength(0)))
    }
}
