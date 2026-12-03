import SwiftUI

/// Play/pause, time, seek bar, volume, speed, and the adjustments panel. Each child reads only the properties it shows.
struct ControlBar: View {
    let model: PlayerModel
    @FocusState private var focusedControl: PlayerControl?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack {
            PlayPauseButton(model: model)
                .focused($focusedControl, equals: .playPause)
            ElapsedTimeText(model: model)
            SeekBar(model: model)
                .focused($focusedControl, equals: .seekBar)
            DurationText(model: model)
            MuteToggle(model: model)
                .focused($focusedControl, equals: .mute)
            VolumeSlider(model: model)
                .focused($focusedControl, equals: .volume)
            SpeedMenu(model: model)
                .focused($focusedControl, equals: .speed)
            AdjustmentsButton(model: model)
                .focused($focusedControl, equals: .adjustments)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: PlayerDesign.controlBarMaxWidth)
        // Solid tint instead of a material: a blur over live video would be recomposited every frame.
        .background(
            .black.opacity(reduceTransparency ? 1 : PlayerDesign.controlBarOpacity),
            in: .rect(cornerRadius: PlayerDesign.controlBarCornerRadius)
        )
        .onHover(perform: hoverChanged)
        .onChange(of: focusedControl) { model.noteActivity() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Playback Controls", bundle: #bundle))
    }

    private func hoverChanged(_ hovering: Bool) {
        model.isHoveringControls = hovering
    }
}
