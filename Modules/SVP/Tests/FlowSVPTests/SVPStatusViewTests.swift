@testable import FlowSVP
import AppKit
import SwiftUI
import Testing

/// The settings page's section lays out in every state.
@MainActor
struct SVPStatusViewTests {
    @Test(arguments: [nil, SVPSocket.opening, .open(path: "/tmp/mpvsocket"), .taken])
    func laysOut(_ socket: SVPSocket?) {
        let host = NSHostingView(rootView: Form { SVPStatusView(socket: socket) }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }
}
