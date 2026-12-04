import AppKit
import SwiftUI

/// The welcome window's app icon and Open…: centered with the name and the drop hint while there are no recent files,
/// else a row above them, where the title bar already names the app.
struct WelcomeIntro: View {
    let isCompact: Bool
    let showOpenPanel: () -> Void

    var body: some View {
        if isCompact {
            HStack(spacing: 12) {
                icon(size: PlayerDesign.welcomeCompactIconSize)
                Spacer()
                openButton
            }
        } else {
            VStack(spacing: 12) {
                icon(size: PlayerDesign.welcomeIconSize)
                VStack(spacing: 4) {
                    // The app name, not translated.
                    Text(verbatim: "Flow")
                        .font(.largeTitle.bold())
                    Text("Drop a video here to play it.", bundle: #bundle)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .fixedSize(horizontal: false, vertical: true)
                openButton
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
    }

    private func icon(size: Double) -> some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .scaledToFit()
            // Shrinks first when the window is short.
            .frame(maxWidth: size, maxHeight: size)
            .accessibilityHidden(true)
    }

    private var openButton: some View {
        Button(action: showOpenPanel) {
            HStack {
                Text("Open…", bundle: #bundle)
                // The File menu's key equivalent, as the menu shows it.
                Text(verbatim: "⌘O")
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
        .fixedSize()
    }
}
