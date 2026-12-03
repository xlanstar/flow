import FlowMedia
import SwiftUI

struct DurationText: View {
    let model: PlayerModel

    var body: some View {
        let duration = model.duration ?? .zero
        Text(TimeFormatting.clock(duration, duration: duration))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("Duration", bundle: #bundle))
            .accessibilityValue(TimeFormatting.spoken(duration))
    }
}
