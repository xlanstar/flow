import FlowPlayerAPI
import SwiftUI

/// Playback speed presets, 0.5–2×.
struct SpeedMenu: View {
    @Bindable var model: PlayerModel

    var body: some View {
        let label = PlaybackRates.label(model.rate)
        ZStack {
            // A macOS menu draws only its label's text, so a hidden menu with the longest preset reserves the width
            // and the seek bar keeps its length when the speed changes.
            Menu(longestPreset) {}
                .hidden()
                // Out of the key view loop and the accessibility tree; only its size matters.
                .disabled(true)
                .accessibilityHidden(true)
            Menu {
                Picker(selection: $model.rate) {
                    ForEach(model.ratePresets, id: \.self) { rate in
                        Text(PlaybackRates.label(rate)).tag(rate)
                    }
                } label: {
                    Text("Playback Speed", bundle: #bundle)
                }
                .pickerStyle(.inline)
            } label: {
                Text(label)
            }
            .accessibilityLabel(Text("Playback Speed", bundle: #bundle))
            .accessibilityValue(label)
            .help(model.hint(.flowUI("Playback Speed"), changing: PropertyKey<Double>.playbackRate.name))
        }
        .monospacedDigit()
        .menuIndicator(.hidden)
        .buttonStyle(.borderless)
        .fixedSize()
    }

    // Digits are monospaced, so the most characters means the widest.
    private var longestPreset: String {
        model.ratePresets.map { PlaybackRates.label($0) }.max { $0.count < $1.count } ?? ""
    }
}
