import FlowModuleSDK
import FlowModuleSDKTesting
import Testing

@MainActor
struct MyModuleTests {
    @Test func activates() throws {
        // Calls flow_module_v0, which this test links. The module's id comes from flowmodule.json. Find components by
        // name, e.g. `host.mediaSource("source")`.
        let host = try TestHost()
        try host.activate()
        #expect(host.logs == [TestHost.LogEntry(.info, "activated")])
    }
}
