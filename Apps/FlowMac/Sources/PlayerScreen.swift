import FlowComposition
import FlowPlayerAPI
import FlowSettingsAPI
import FlowUI
import SwiftUI
import UniformTypeIdentifiers

/// The player with file opening: the welcome window, drop, Open panel, Open URL sheet, and error alert; the settings
/// window, where a `.flowmodule` opened is installed; and the alerts of past crashes.
struct PlayerScreen: View {
    @Bindable var app: AppModel
    @Bindable var model: PlayerModel
    /// Written by the drop destination, read only by `DropHighlight`: a drag does not build this body again.
    @State private var isDropTargeted = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        PlayerView(model: model, moduleViews: app.player?.moduleViews) {
            VideoSurface(app: app)
                .accessibilityElement()
                .accessibilityLabel("Video")
                .accessibilityValue(model.title)
        } placeholder: {
            WelcomeScreen(app: app)
        }
        .frame(minWidth: PlayerDesign.minimumContentSize.width, minHeight: PlayerDesign.minimumContentSize.height)
        .navigationTitle(model.title)
        .onChange(of: model.headerVisible, initial: true) { app.window.setButtonsVisible(model.headerVisible) }
        .overlay { DropHighlight(isTargeted: $isDropTargeted) }
        .dropDestination(for: URL.self, action: drop) { isDropTargeted = $0 }
        .fileImporter(isPresented: $app.isImporterPresented, allowedContentTypes: [.audiovisualContent], onCompletion: app.importerFinished)
        .sheet(isPresented: $app.isOpenURLPresented) {
            OpenURLView(schemes: model.player.value(of: .playbackSchemes)) { app.open($0) }
        }
        .alert("Can’t Play the File", isPresented: $model.isShowingError, presenting: model.errorMessage) { _ in
        } message: { message in
            Text(message)
        }
        .onChange(of: app.settings?.issues ?? [], initial: true) { app.settingsIssuesChanged($1) }
        .onChange(of: app.isSettingsRequested, initial: true) {
            guard app.isSettingsRequested else { return }
            app.isSettingsRequested = false
            openSettings()
        }
        .alert("Problems in Settings", isPresented: $app.isShowingSettingsAlert, presenting: app.settingsAlert) { _ in
        } message: { issues in
            Text(issues.map { String(localized: $0.message) }.joined(separator: "\n"))
        }
        .crashNoticeAlert(app.crashes, showModules: showModules, restartInSafeMode: app.restartInSafeMode)
    }

    private func showModules() {
        app.moduleInstall?.showModulesPage()
        openSettings()
    }

    private func drop(_ urls: [URL], _: CGPoint) -> Bool {
        app.open(urls)
    }
}
