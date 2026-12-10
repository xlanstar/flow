@testable import MyModule
import FlowModuleSDK
import FlowModuleSDKTesting
import Testing

@MainActor
struct MyModuleTests {
    @Test func activates() throws {
        // The module's id comes from flowmodule.json. Find components by name, e.g. `host.videoDecoder("decoder")`.
        let host = try TestHost(MyModuleModule.self)
        try host.activate()
        #expect(host.logs == [TestHost.LogEntry(.info, "activated")])
    }
}
