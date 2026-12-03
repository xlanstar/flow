import SwiftUI

/// Shown until media is loaded.
struct EmptyPlayerView: View {
    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No Video", bundle: #bundle)
            } icon: {
                Image(systemName: "film")
            }
        } description: {
            Text("Drop a video here, or choose File › Open… (⌘O).", bundle: #bundle)
        }
    }
}
