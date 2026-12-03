public import Synchronization

/// Fixed-capacity single-producer/single-consumer lock-free queue.
///
/// Storage is allocated once in `init`; `push`, `pop`, and `peek` never lock or allocate,
/// so both ends may run on real-time threads.
/// Exactly one thread at a time may produce and one may consume; `count` is safe from any thread.
// @unchecked: producer-only and consumer-only fields are each touched by one thread; the shared indices are atomics.
public final class SPSCRing<Element>: @unchecked Sendable {
    /// Power of two ≥ the requested capacity.
    public let capacity: Int
    @usableFromInline let mask: Int
    @usableFromInline let storage: UnsafeMutablePointer<Element>

    // Padding keeps the producer and consumer indices on separate 128-byte cache lines (Apple silicon).
    // swiftlint:disable:next large_tuple unused_declaration - Inline padding; never read.
    private let padding0: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Next index to write; monotonic, written by the producer.
    @usableFromInline let tail = Atomic<Int>(0)
    // Unchecked here and on `consumerTail`: each belongs to one thread, and a dynamic check would cost every push or pop.
    /// Producer's last view of `head`, refreshed only when the ring looks full.
    @exclusivity(unchecked) @usableFromInline var producerHead = 0
    // swiftlint:disable:next large_tuple unused_declaration - Inline padding; never read.
    private let padding1: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Next index to read; monotonic, written by the consumer.
    @usableFromInline let head = Atomic<Int>(0)
    /// Consumer's last view of `tail`, refreshed only when the ring looks empty.
    @exclusivity(unchecked) @usableFromInline var consumerTail = 0

    /// - Parameter capacity: Rounded up to a power of two.
    public init(capacity: Int) {
        precondition(capacity > 0, "SPSCRing capacity must be positive")
        self.capacity = 1 << (Int.bitWidth - (capacity - 1).leadingZeroBitCount)
        mask = self.capacity - 1
        storage = .allocate(capacity: self.capacity)
    }

    deinit {
        let first = head.load(ordering: .relaxed)
        let end = tail.load(ordering: .relaxed)
        for index in first..<end {
            (storage + (index & mask)).deinitialize(count: 1)
        }
        storage.deallocate()
    }

    // MARK: Producer

    /// Appends `element`; returns `false` if the ring is full.
    @inlinable
    public func push(_ element: consuming Element) -> Bool {
        let index = tail.load(ordering: .relaxed)
        if index - producerHead == capacity {
            producerHead = head.load(ordering: .acquiring)
            if index - producerHead == capacity { return false }
        }
        (storage + (index & mask)).initialize(to: element)
        tail.store(index + 1, ordering: .releasing)
        return true
    }

    // MARK: Consumer

    /// Removes and returns the oldest element, or `nil` if empty.
    @inlinable
    public func pop() -> Element? {
        let index = head.load(ordering: .relaxed)
        if index == consumerTail {
            consumerTail = tail.load(ordering: .acquiring)
            if index == consumerTail { return nil }
        }
        let element = (storage + (index & mask)).move()
        head.store(index + 1, ordering: .releasing)
        return element
    }

    /// Copy of the element `offset` positions after the oldest, or `nil` if there are not that many.
    @inlinable
    public func peek(_ offset: Int = 0) -> Element? {
        let index = head.load(ordering: .relaxed) + offset
        if index >= consumerTail {
            consumerTail = tail.load(ordering: .acquiring)
            if index >= consumerTail { return nil }
        }
        return storage[index & mask]
    }

    /// Removes the oldest element without returning it; returns `false` if empty.
    @inlinable
    @discardableResult
    public func dropFirst() -> Bool {
        pop() != nil
    }

    // MARK: Any thread

    /// Elements currently queued; exact on the producer or consumer thread, a snapshot elsewhere.
    @inlinable
    public var count: Int {
        let first = head.load(ordering: .acquiring)
        let end = tail.load(ordering: .acquiring)
        return min(max(end - first, 0), capacity)
    }

    @inlinable
    public var isEmpty: Bool { count == 0 }
}
