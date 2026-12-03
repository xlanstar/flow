import SwiftUI

/// Window content: the player, or why it could not start.
struct PlayerWindow: View {
    let app: AppModel

    var body: some View {
        if let model = app.playerModel {
            PlayerScreen(app: app, model: model)
        } else {
            ContentUnavailableView(
                "Flow Can’t Start",
                systemImage: "exclamationmark.triangle",
                description: Text(app.startupError ?? "")
            )
        }
    }
}
