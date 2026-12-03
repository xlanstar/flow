public import Synchronization

/// Fixed-capacity single-producer/single-consumer ring of `Float` samples for PCM audio.
///
/// Bulk `write`/`read` copy contiguous runs without locking or allocating; safe on the Audio render thread.
/// Positions are monotonic sample counts, so callers can map them to media time.
// @unchecked: same ownership rules as `SPSCRing`.
@_spi(Benchmark) public final class SampleRing: @unchecked Sendable {
    /// Power of two ≥ the requested capacity, in samples.
    public let capacity: Int
    @usableFromInline let mask: Int
    @usableFromInline let storage: UnsafeMutablePointer<Float>

    // Padding keeps the producer and consumer indices on separate 128-byte cache lines (Apple silicon), as in `SPSCRing`.
    // swiftlint:disable:next large_tuple unused_declaration - Inline padding; never read.
    private let padding0: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Total samples written; written by the producer.
    @usableFromInline let writeIndex = Atomic<Int>(0)
    // swiftlint:disable:next large_tuple unused_declaration - Inline padding; never read.
    private let padding1: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Total samples read or skipped; written by the consumer.
    @usableFromInline let readIndex = Atomic<Int>(0)

    public init(capacity: Int) {
        precondition(capacity > 0, "SampleRing capacity must be positive")
        self.capacity = 1 << (Int.bitWidth - (capacity - 1).leadingZeroBitCount)
        mask = self.capacity - 1
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        storage.deallocate()
    }

    // MARK: Producer

    /// Samples that `write` can accept now.
    @inlinable
    public var writableCount: Int {
        capacity - (writeIndex.load(ordering: .relaxed) - readIndex.load(ordering: .acquiring))
    }

    /// Total samples written so far.
    @inlinable
    public var writePosition: Int { writeIndex.load(ordering: .relaxed) }

    /// Copies as many samples as fit; returns the number written.
    @inlinable
    @discardableResult
    public func write(_ samples: UnsafeBufferPointer<Float>) -> Int {
        let position = writeIndex.load(ordering: .relaxed)
        let free = capacity - (position - readIndex.load(ordering: .acquiring))
        let count = min(free, samples.count)
        guard count > 0, let source = samples.baseAddress else { return 0 }
        let start = position & mask
        let first = min(count, capacity - start)
        (storage + start).update(from: source, count: first)
        if first < count {
            storage.update(from: source + first, count: count - first)
        }
        writeIndex.store(position + count, ordering: .releasing)
        return count
    }

    // MARK: Consumer

    /// Samples that `read` can return now.
    @inlinable
    public var readableCount: Int {
        writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .relaxed)
    }

    /// Total samples read or skipped so far.
    @inlinable
    public var readPosition: Int { readIndex.load(ordering: .relaxed) }

    /// Copies up to `destination.count` samples; returns the number read.
    @inlinable
    @discardableResult
    public func read(into destination: UnsafeMutableBufferPointer<Float>) -> Int {
        let position = readIndex.load(ordering: .relaxed)
        let count = min(writeIndex.load(ordering: .acquiring) - position, destination.count)
        guard count > 0, let target = destination.baseAddress else { return 0 }
        let start = position & mask
        let first = min(count, capacity - start)
        target.update(from: storage + start, count: first)
        if first < count {
            (target + first).update(from: storage, count: count - first)
        }
        readIndex.store(position + count, ordering: .releasing)
        return count
    }

    /// Drops up to `count` samples; returns the number dropped.
    @inlinable
    @discardableResult
    public func skip(_ count: Int) -> Int {
        let position = readIndex.load(ordering: .relaxed)
        let skipped = min(writeIndex.load(ordering: .acquiring) - position, max(count, 0))
        readIndex.store(position + skipped, ordering: .releasing)
        return skipped
    }

    // MARK: Any thread

    /// Samples queued; a snapshot off the producer and consumer threads.
    @inlinable
    public var count: Int {
        let read = readIndex.load(ordering: .acquiring)
        return min(max(writeIndex.load(ordering: .acquiring) - read, 0), capacity)
    }
}
