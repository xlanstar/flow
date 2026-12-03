@testable import FlowEngine
import Testing

/// `LoadCoordinator` on its own: which load is current, and where each pipeline's events go.
@MainActor
struct LoadCoordinatorTests {
    let event = PipelineEvent.audioOutputFormat

    @Test func eventsWaitUntilLoaded() {
        let loads = LoadCoordinator()
        let ticket = loads.begin()
        loads.build(ticket)
        #expect(!loads.admit(event, from: ticket), "Held while building")
        #expect(loads.finish(ticket).count == 1)
        #expect(loads.admit(event, from: ticket))
    }

    /// The media loaded keeps its events while a newer load opens, until that load unloads it.
    @Test func mediaPlaysOnWhileTheNextOpens() {
        let loads = LoadCoordinator()
        let first = loads.begin()
        loads.build(first)
        _ = loads.finish(first)

        let second = loads.begin()
        #expect(!loads.isCurrent(first) && loads.isCurrent(second))
        #expect(loads.admit(event, from: first) && loads.isLoaded(first))
        loads.unloaded()
        #expect(!loads.admit(event, from: first) && !loads.isLoaded(first))
        loads.build(second)
        #expect(!loads.admit(event, from: first))
    }

    /// A newer load or a stop supersedes a load in any phase and drops the events it held.
    @Test(arguments: [false, true])
    func supersededLoadDropsItsEvents(byStop: Bool) {
        let loads = LoadCoordinator()
        let first = loads.begin()
        loads.build(first)
        #expect(!loads.admit(event, from: first))

        if byStop {
            loads.cancel()
        } else {
            let second = loads.begin()
            loads.build(second)
            #expect(loads.finish(second).isEmpty, "The first load's events are not the second's")
        }
        #expect(!loads.isCurrent(first))
        #expect(!loads.admit(event, from: first))
    }

    /// Superseding a load while it opens or builds, by a newer load or a stop, cancels its media; once it binds the
    /// display, its pipeline stops it.
    @Test(arguments: [false, true], [false, true])
    func supersedingCancelsTheMedia(building: Bool, byStop: Bool) {
        let loads = LoadCoordinator()
        let first = loads.begin()
        if building { loads.build(first) }
        if byStop {
            loads.cancel()
        } else {
            _ = loads.begin()
        }
        #expect(first.cancellation.isCancelled)
    }

    @Test func loadedMediaIsNotCancelled() {
        let loads = LoadCoordinator()
        let first = loads.begin()
        loads.build(first)
        _ = loads.finish(first)
        _ = loads.begin()
        #expect(!first.cancellation.isCancelled, "Plays on until the next load unloads it")
    }

    @Test func failedLoadIsIdle() {
        let loads = LoadCoordinator()
        let ticket = loads.begin()
        loads.build(ticket)
        loads.fail(ticket)
        #expect(!loads.isCurrent(ticket))
        guard case .idle = loads.phase else {
            Issue.record("Expected idle, got \(loads.phase)")
            return
        }
    }
}
