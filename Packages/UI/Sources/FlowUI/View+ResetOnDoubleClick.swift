import SwiftUI

extension View {
    /// Double-clicking a slider sets it back to its default. VoiceOver and Voice Control get the same as a named action,
    /// as a double-click has no keyboard equivalent.
    func resetsOnDoubleClick(perform reset: @escaping () -> Void) -> some View {
        // Simultaneous: the slider's own tracking still moves the knob.
        simultaneousGesture(TapGesture(count: 2).onEnded(reset))
            .accessibilityAction(named: Text("Reset", bundle: #bundle), reset)
    }
}
