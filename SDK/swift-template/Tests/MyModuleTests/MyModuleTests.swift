@testable import MyModule
import FlowModuleSDK
import FlowModuleSDKTesting
import Testing

@MainActor
struct MyModuleTests {
    @Test func activates() throws {
        // A closure: passing flowModuleV0 itself would define flow_module_v0 again in the tests.
        let host = try TestHost(moduleID: "com.example.mymodule", entry: { FlowModuleSDK.entry(MyModuleModule.self, host: $0, module: $1, error: $2) })
        try host.activate()
        #expect(host.logs == [TestHost.LogEntry(.info, "activated")])
    }
}
