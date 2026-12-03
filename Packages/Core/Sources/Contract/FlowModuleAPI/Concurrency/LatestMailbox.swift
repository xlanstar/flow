public import Synchronization

/// Hands the latest value from one producer thread to one consumer thread; a newer value replaces one not taken yet, so
/// a burst never fills up and never loses the latest (docs/architecture/engine.md#spsc-ring-buffer).
///
/// Triple buffer: each side owns one slot and they swap the third through one atomic, so both ends are wait-free and
/// allocation-free. A value replaced before it was taken is released on the producer thread.
// @unchecked: `back` and its slot belong to the producer, `front` and its slot to the consumer; `state` hands the third
// slot over.
public final class LatestMailbox<Value>: @unchecked Sendable {
    @usableFromInline static var fresh: UInt8 { 4 }

    @usableFromInline let slots: UnsafeMutablePointer<Value?>
    /// Index of the shared slot, plus `fresh` while it holds a value not taken yet.
    @usableFromInline let state = Atomic<UInt8>(1)
    /// Producer's slot.
    private var back = 0
    // Unchecked: only the consumer touches it, and a dynamic check would cost every `take`.
    /// Consumer's slot.
    @exclusivity(unchecked) @usableFromInline var front = 2

    public init() {
        slots = .allocate(capacity: 3)
        slots.initialize(repeating: nil, count: 3)
    }

    deinit {
        slots.deinitialize(count: 3)
        slots.deallocate()
    }

    /// Producer. Replaces any value not taken yet.
    public func post(_ value: Value) {
        slots[back] = value
        let shared = state.exchange(UInt8(back) | Self.fresh, ordering: .acquiringAndReleasing)
        back = Int(shared & 3)
        // Released here, not by the consumer, if it was never taken.
        slots[back] = nil
    }

    /// Consumer. The latest value posted since the last `take`, or `nil`.
    @inlinable
    public func take() -> Value? {
        guard state.load(ordering: .relaxed) & Self.fresh != 0 else { return nil }
        let shared = state.exchange(UInt8(front), ordering: .acquiringAndReleasing)
        front = Int(shared & 3)
        return slots[front].take()
    }

    /// Any thread: a value waits to be taken; for wait conditions.
    public var hasValue: Bool { state.load(ordering: .acquiring) & Self.fresh != 0 }
}
