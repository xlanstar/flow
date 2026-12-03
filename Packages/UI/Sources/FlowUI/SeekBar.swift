import FlowMedia
import SwiftUI

/// Dragging previews with `.keyframe` seeks; releasing, arrow keys, and VoiceOver seek `.exact`. Hovering shows the time
/// and a thumbnail above the pointer.
struct SeekBar: View {
    @Bindable var model: PlayerModel
    @State private var hoverLocation: Double?
    @State private var width = 0.0

    var body: some View {
        let position = TimeFormatting.spoken(model.shownPosition)
        let duration = TimeFormatting.spoken(model.duration ?? .zero)
        Slider(value: $model.seekBarValue, in: model.seekBarRange, onEditingChanged: model.setScrubbing) {
            Text("Playback Position", bundle: #bundle)
        }
        .labelsHidden()
        .disabled(model.duration == nil)
        .accessibilityValue(Text("\(position) of \(duration)", bundle: #bundle))
        .onGeometryChange(for: Double.self) { $0.size.width } action: { width = $0 }
        .onContinuousHover(perform: hoverChanged)
        .overlay(alignment: .topLeading) {
            // Dragging already previews in the video.
            if let hoverLocation, !model.isScrubbing, let time = model.seekTime(at: hoverLocation, width: width) {
                SeekPreview(model: model, time: time, location: hoverLocation, barWidth: width)
                    .allowsHitTesting(false)
                    // Pointer-only; VoiceOver reads the position as the bar's value.
                    .accessibilityHidden(true)
            }
        }
    }

    private func hoverChanged(_ phase: HoverPhase) {
        switch phase {
        case .active(let location): hoverLocation = location.x
        case .ended: hoverLocation = nil
        }
    }
}
