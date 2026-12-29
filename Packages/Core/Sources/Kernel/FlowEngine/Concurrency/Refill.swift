/// Hysteresis of a producer that refills a queue in bursts (docs/architecture/engine.md#batched-wakeups): after the level
/// reaches `high` the producer waits until it falls to `low`, then refills to `high` at once.
///
/// Not synchronized: only the producer thread owns it.
struct Refill {
    let low: Int
    let high: Int
    /// Refilling toward `high`; `false` while waiting for `low`.
    private(set) var active = true

    init(low: Int, high: Int) {
        precondition(low >= 0 && low < high, "Refill needs 0 <= low < high, got low \(low), high \(high)")
        self.low = low
        self.high = high
    }

    /// Whether the producer may add an item; updates `active`. Idempotent, so wait conditions may call it.
    /// - Parameters:
    ///   - level: Items queued; at or below `low` starts a refill.
    ///   - pending: Items produced but not queued yet (inside a decoder); count toward `high` only.
    mutating func admits(level: Int, pending: Int = 0) -> Bool {
        if level <= low { active = true }
        if level + pending >= high { active = false }
        return active
    }

    /// Refills from any level again, e.g. after a flush.
    mutating func reset() {
        active = true
    }
}
