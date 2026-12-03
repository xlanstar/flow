import SwiftUI

/// Under a section of settings that are only where playback starts.
struct StartingValuesFooter: View {
    var body: some View {
        Text("Flow starts with these values. Changes from the controls or keys last until you quit.", bundle: #bundle)
            .foregroundStyle(.secondary)
    }
}
