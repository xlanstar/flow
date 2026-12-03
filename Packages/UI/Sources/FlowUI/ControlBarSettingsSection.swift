import SwiftUI

/// Puts the control bar back where it starts; the player window moves it by dragging.
struct ControlBarSettingsSection: View {
    @AppStorage(ControlBarPlacement.storageKey) private var placement = ControlBarPlacement.standard

    var body: some View {
        Section {
            LabeledContent {
                Button(action: resetPlacement) {
                    Text("Reset Position", bundle: #bundle)
                }
                .disabled(placement == .standard)
            } label: {
                Text("Position", bundle: #bundle)
            }
        } header: {
            Text("Control Bar", bundle: #bundle)
        } footer: {
            Text("Drag the control bar by its background to move it; double-click the background to put it back.", bundle: #bundle)
                .foregroundStyle(.secondary)
        }
    }

    private func resetPlacement() {
        placement = .standard
    }
}
