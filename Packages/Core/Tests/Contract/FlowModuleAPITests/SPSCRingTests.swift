import FlowModuleAPI
import Foundation
import Synchronization
import Testing

/// Runs `body` on a dedicated `Thread`, as the data plane does, and returns when it finishes.
func onThread(_ name: String, _ body: @escaping @Sendable () -> Void) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let thread = Thread {
            body()
            continuation.resume()
        }
        thread.name = name
        thread.start()
    }
}

struct SPSCRingTests {
    @Test func roundsCapacityUpToPowerOfTwo() {
        #expect(SPSCRing<Int>(capacity: 1).capacity == 1)
        #expect(SPSCRing<Int>(capacity: 5).capacity == 8)
        #expect(SPSCRing<Int>(capacity: 16).capacity == 16)
    }

    @Test func fifoWithFullAndEmpty() {
        let ring = SPSCRing<Int>(capacity: 4)
        #expect(ring.pop() == nil)
        for value in 0..<4 { #expect(ring.push(value)) }
        #expect(!ring.push(99))
        #expect(ring.count == 4)
        #expect(ring.peek() == 0)
        #expect(ring.peek(3) == 3)
        #expect(ring.peek(4) == nil)
        #expect(ring.pop() == 0)
        #expect(ring.push(4))
        #expect((0..<4).map { _ in ring.pop() } == [1, 2, 3, 4])
        #expect(ring.isEmpty)
    }

    @Test func releasesRemainingElementsOnDeinit() {
        final class Token: Sendable {}
        weak var weakToken: Token?
        do {
            let ring = SPSCRing<Token>(capacity: 2)
            let token = Token()
            weakToken = token
            _ = ring.push(token)
        }
        #expect(weakToken == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func preservesOrderAcrossThreads() async {
        let ring = SPSCRing<Int>(capacity: 64)
        let count = 1_000_000
        let mismatches = ManagedCounter()
        async let producer: Void = onThread("producer") {
            var next = 0
            while next < count {
                if ring.push(next) { next += 1 }
            }
        }
        async let consumer: Void = onThread("consumer") {
            var expected = 0
            while expected < count {
                guard let value = ring.pop() else { continue }
                if value != expected { mismatches.increment() }
                expected += 1
            }
        }
        _ = await (producer, consumer)
        #expect(mismatches.value == 0)
        #expect(ring.isEmpty)
    }
}

/// Counter shared across test threads.
final class ManagedCounter: Sendable {
    private let storage = Synchronization.Atomic<Int>(0)
    func increment() { storage.wrappingAdd(1, ordering: .relaxed) }
    func decrement() { storage.wrappingSubtract(1, ordering: .relaxed) }
    var value: Int { storage.load(ordering: .relaxed) }
}
