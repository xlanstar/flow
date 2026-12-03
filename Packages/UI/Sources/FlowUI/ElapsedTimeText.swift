import SwiftUI

/// Current position; redraws with `playback.position` only while the controls are shown.
struct ElapsedTimeText: View {
    let model: PlayerModel

    var body: some View {
        let position = model.shownPosition
        Text(TimeFormatting.clock(position, duration: model.duration))
            .monospacedDigit()
            .accessibilityLabel(Text("Elapsed Time", bundle: #bundle))
            .accessibilityValue(TimeFormatting.spoken(position))
    }
}
