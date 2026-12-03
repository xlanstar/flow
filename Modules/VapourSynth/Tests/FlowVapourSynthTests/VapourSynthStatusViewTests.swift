@testable import FlowVapourSynth
import AppKit
import SwiftUI
import Testing

/// The settings page's status lays out in every state.
@MainActor
struct VapourSynthStatusViewTests {
    @Test(arguments: [
        VapourSynthAvailability.locating,
        .found(VapourSynthModuleTests.installation),
        .found(VapourSynthInstallation(library: "/x/libvsscript.dylib", python: "/x/bin/python3.14")),
        .unavailable(VapourSynthModuleTests.missing),
        .unavailable(.anotherLibraryLoaded("/y/libvsscript.dylib")),
    ])
    func laysOut(_ availability: VapourSynthAvailability) {
        let host = NSHostingView(rootView: Form { VapourSynthStatusView(availability: availability) }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }

    @Test func offersHomebrewOnlyWhenInstallingHelps() {
        #expect(VapourSynthUnavailable.notInstalled(searched: []).needsInstall)
        #expect(VapourSynthUnavailable.pythonNotFound(library: "/x", python: nil).needsInstall)
        #expect(!VapourSynthUnavailable.anotherLibraryLoaded("/x").needsInstall)
    }
}
