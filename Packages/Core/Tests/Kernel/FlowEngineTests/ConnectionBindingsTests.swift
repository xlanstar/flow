@testable import FlowEngine
import FlowDiagnostics
import FlowModuleAPI
import Foundation
import Testing

/// `ConnectionBindings`: the connection releases what drawing held only once its last binding unbinds.
@MainActor
struct ConnectionBindingsTests {
    final class CountingConnection: DisplayConnection {
        var idleReleases = 0

        func makePipeline(_ plan: DisplayPlan, nodes: [any ShaderNode], states: [(any NodeState)?]) throws -> any DisplayPipeline {
            throw CocoaError(.featureUnsupported)
        }

        func releaseIdleResources() {
            idleReleases += 1
        }

        var statistics: DisplayCounters { DisplayCounters() }
    }

    let connection = CountingConnection()
    let first = NSObject()
    let second = NSObject()

    @Test("Overlapping bindings (a superseded load and the next): only the last to unbind releases")
    func lastBindingReleases() {
        let bindings = ConnectionBindings(connection)
        bindings.insert(ObjectIdentifier(first))
        bindings.insert(ObjectIdentifier(second))
        bindings.remove(ObjectIdentifier(first))
        #expect(connection.idleReleases == 0)
        bindings.remove(ObjectIdentifier(second))
        #expect(connection.idleReleases == 1)
    }

    @Test("Unbinding twice, or without having bound, does not release under another binding")
    func repeatedUnbindCountsOnce() {
        let bindings = ConnectionBindings(connection)
        bindings.insert(ObjectIdentifier(first))
        bindings.insert(ObjectIdentifier(second))
        bindings.remove(ObjectIdentifier(first))
        bindings.remove(ObjectIdentifier(first))
        bindings.remove(ObjectIdentifier(NSObject()))
        #expect(connection.idleReleases == 0)
        bindings.remove(ObjectIdentifier(second))
        bindings.remove(ObjectIdentifier(second))
        #expect(connection.idleReleases == 1)
    }
}
