@testable import FlowEngine
import FlowModuleAPI
import FlowTestSupport
import Testing

/// `PlayerSession.acceptedPixelFormats(display:)`: what the video decoder's downstream accepts
/// (docs/architecture/engine.md#decoding).
@MainActor
struct AcceptedPixelFormatsTests {
    @Test func downstreamIsTheDisplayRuntime() {
        let runtime = MockDisplayRuntime(acceptedPixelFormats: [.nv12, .p010])
        #expect(PlayerSession.acceptedPixelFormats(display: runtime) == [.nv12, .p010])
    }

    /// Without a display, video is not decoded.
    @Test func noDisplayAcceptsNothing() {
        #expect(PlayerSession.acceptedPixelFormats(display: nil).isEmpty)
    }
}
