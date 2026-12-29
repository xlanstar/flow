import FlowCLI
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import FlowUI
import Foundation
import os

// flow (docs/cli.md): `flow://open` links and command lines.
extension AppModel {
    func open(_ request: OpenRequest) {
        // Web pages can open `flow://` links, so they never install a module (docs/architecture/modules.md#installation).
        if ModuleInstallModel.isModuleFile(request.media) {
            playerModel?.errorMessage = String(localized: "To install a module, open the .flowmodule file in Finder or in Settings › Modules.")
            return
        }
        if request.fullScreen, let api {
            do {
                try api.set(.windowFullScreen, to: true)
            } catch {
                Self.log.failure(.error, "window.fullscreen", error)
            }
        }
        open(request.media, start: request.start.map { MediaTime(seconds: $0) }, paused: request.paused)
    }

    /// Started; `nil` if the socket cannot be made.
    func makeCommandServer() -> CommandServer? {
        let server = CommandServer { [weak self] line in
            guard let self else { return "Flow is quitting" }
            return await run(line)
        }
        do {
            try server.start()
            return server
        } catch {
            Self.log.publish(.error, "command server: \(error.localizedDescription)")
            return nil
        }
    }

    /// Runs `line` as a key binding's (`PlayerAPI.execute(line:)`); returns the error to print.
    private func run(_ line: String) async -> String? {
        guard let api else { return startupError }
        do {
            try await api.execute(line: line)
            return nil
        } catch {
            return failureMessage(for: error)
        }
    }
}
