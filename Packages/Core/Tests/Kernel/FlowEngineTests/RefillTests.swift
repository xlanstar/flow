@testable import FlowEngine
import Testing

struct RefillTests {
    /// `admits` for each `(level, pending)` in turn, on one `Refill(low: 2, high: 5)`.
    static func admitted(_ steps: [(level: Int, pending: Int)], reset: Set<Int> = []) -> [Bool] {
        var refill = Refill(low: 2, high: 5)
        return steps.enumerated().map { index, step in
            if reset.contains(index) { refill.reset() }
            return refill.admits(level: step.level, pending: step.pending)
        }
    }

    @Test func refillsFromLowWaterToHighWater() {
        // Filling, draining above the low water, then refilling from it.
        let levels = [0, 1, 2, 3, 4, 5, 4, 3, 4, 3, 2, 3, 4, 5, 6, 5]
        let admitted = Self.admitted(levels.map { ($0, 0) })
        #expect(admitted == [true, true, true, true, true, false, false, false, false, false, true, true, true, false, false, false])
    }

    @Test func pendingCountsTowardHighWaterOnly() {
        let admitted = Self.admitted([
            (level: 1, pending: 4), // Queued plus pending reach the high water.
            (level: 3, pending: 0), // Above the low water the refill stays stopped.
            (level: 2, pending: 2), // Pending does not hold off the low water.
            (level: 3, pending: 1),
        ])
        #expect(admitted == [false, false, true, true])
    }

    @Test func checkingAgainChangesNothing() {
        #expect(Self.admitted([(5, 0), (3, 0), (3, 0)]) == [false, false, false])
        #expect(Self.admitted([(2, 0), (4, 0), (4, 0)]) == [true, true, true])
    }

    @Test func resetRefillsAboveLowWater() {
        #expect(Self.admitted([(5, 0), (4, 0), (4, 0)], reset: [2]) == [false, false, true])
    }
}
