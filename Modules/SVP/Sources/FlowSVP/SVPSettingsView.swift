import SwiftUI

/// The module's settings page: SVP Manager's socket.
struct SVPSettingsView: View {
    let model: SVPModel

    var body: some View {
        Form {
            SVPStatusView(socket: model.socket)
        }
        .formStyle(.grouped)
    }
}
