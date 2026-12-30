import FlowCLI
import FlowDiagnostics
import FlowMedia
import FlowPlayerAPI
import FlowUI
import Foundation
import os

// flow (docs/cli.md): `flow://` links and command lines.
extension AppModel {
    /// Prepares the first `.flowmodule` file, or else the module of a `flow://install` link, for the user to confirm in
    /// the settings window; `false` without one.
    func prepareModule(from urls: [URL]) -> Bool {
        guard let moduleInstall else { return false }
        if let file = urls.first(where: ModuleInstallModel.isModuleFile) {
            moduleInstall.prepare(file)
        } else if let request = urls.lazy.compactMap(InstallRequest.init(url:)).first {
            moduleInstall.prepareListed(request.id)
        } else {
            return false
        }
        isSettingsRequested = true
        return true
    }

    func open(_ request: OpenRequest) {
        // Web pages can open `flow://` links, so none installs a module from a URL (docs/architecture/modules.md#installation).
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
