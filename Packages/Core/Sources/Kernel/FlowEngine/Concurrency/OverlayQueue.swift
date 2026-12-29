public import FlowModuleAPI
import Synchronization

/// One overlay change: from `start` until the next entry's start, `frame` is on screen (`nil` clears it).
@_spi(Benchmark) public struct OverlayEntry: Sendable {
    /// Media time in nanoseconds.
    public var start: Int64
    public var frame: OverlayFrame?
    /// Entries of an older serial than `OverlayQueue.serial` are stale.
    public var serial: UInt32

    public init(start: Int64, frame: OverlayFrame?, serial: UInt32) {
        self.start = start
        self.frame = frame
        self.serial = serial
    }
}

/// Overlays rendered ahead by the Subtitle thread for the Render thread (docs/architecture/subtitles.md#overlay-queue).
///
/// Single producer (Subtitle thread), single consumer (Render thread); entries are in increasing `start` within a
/// serial. The producer starts a new serial to replace what it queued (seek, a late event, a new target); the consumer
/// drops older serials but keeps showing its current overlay until the new serial's first entry arrives.
@_spi(Benchmark) public final class OverlayQueue: Sendable {
    /// Taking entries down to `EngineConfiguration.overlayLowWater` wakes the Subtitle thread.
    let ring: WakingRing<OverlayEntry, NoWakeup>
    /// Subtitle thread. Serial of the entries it writes now; stored before them.
    let serial = Atomic<UInt32>(0)
    /// Subtitle thread. Display time (ns) at which the Render thread wakes it to render further; `.max` for never.
    let refillAt = Atomic<Int64>(.max)
    /// Wakes a Render thread whose vsync stopped (paused), so it draws a due overlay.
    private let consumer = AtomicLazyReference<RunLoopWakeup>()

    public convenience init(capacity: Int) {
        self.init(capacity: capacity, lowWater: 0, producerWakeup: Wakeup())
    }

    /// - Parameter producerWakeup: The Subtitle thread's; the Render thread is woken through `attach`.
    init(capacity: Int, lowWater: Int, producerWakeup: Wakeup) {
        ring = WakingRing(capacity: capacity, lowWater: lowWater, producer: producerWakeup, waitsWhenFull: false, consumer: NoWakeup())
    }

    var isFull: Bool { ring.isFull }

    /// Producer. Returns `false` if full; the entry is not queued.
    @discardableResult
    public func push(_ entry: OverlayEntry) -> Bool {
        ring.push(entry)
    }

    /// Control plane, once: the Render loop that reads this queue.
    func attach(_ wake: RunLoopWakeup) {
        _ = consumer.storeIfNil(wake)
    }

    /// Producer. After writing an entry that is already due.
    func wakeConsumer() {
        consumer.load()?.signal()
    }
}

/// The overlay on screen, chosen by display time (docs/architecture/subtitles.md#overlay-queue). Render thread only;
/// allocation-free.
@_spi(Benchmark) public struct OverlaySelector: Sendable {
    public private(set) var current: OverlayEntry?

    public init() {}

    /// Takes the entries due at `time` (nanoseconds); returns whether the overlay changed.
    public mutating func select(from queue: OverlayQueue, time: Int64) -> Bool {
        let latest = queue.serial.load(ordering: .acquiring)
        var changed = false
        while let head = queue.ring.peek() {
            // Serials only grow; a newer one than `latest` was stored after the load above.
            if Generation(head.serial).isOlder(than: Generation(latest)) {
                queue.ring.dropFirst()
                continue
            }
            // A new serial's first entry starts no later than the clock when written, or where a seek's clock is about to
            // hold, so it is taken at once.
            guard head.serial != current?.serial || head.start <= time else { break }
            let previous = current?.frame
            current = queue.ring.pop()
            if let frame = current?.frame {
                if !frame.isSame(as: previous) { changed = true }
            } else if previous != nil {
                changed = true
            }
        }
        if time >= queue.refillAt.load(ordering: .relaxed) { queue.ring.wakeProducer() }
        return changed
    }

    /// Forgets the current overlay (queue replaced).
    public mutating func reset() {
        current = nil
    }
}
