public import FlowModuleAPI

/// When taking from a queue wakes its producer (docs/architecture/engine.md#batched-wakeups): at or below the low water, where
/// the producer refills in one burst, or, if the producer waits on a full queue at any level, when it was full.
@usableFromInline
struct RefillWakeup: Sendable {
    @usableFromInline let producer: Wakeup
    @usableFromInline let lowWater: Int
    /// The capacity if the producer waits on a full queue; `.max` if it drops what does not fit or stops at a high water.
    @usableFromInline let full: Int

    init(producer: Wakeup, lowWater: Int, capacity: Int, waitsWhenFull: Bool) {
        precondition(lowWater >= 0 && lowWater < capacity, "low water \(lowWater) outside the capacity \(capacity)")
        self.producer = producer
        self.lowWater = lowWater
        full = waitsWhenFull ? capacity : .max
    }

    /// Consumer, after taking `taken` items with `remaining` left; above the low water a wakeup changes nothing.
    @inlinable
    func didTake(_ taken: Int, remaining: Int) {
        if remaining <= lowWater || remaining >= full &- taken { producer.signal() }
    }
}

/// How a push reaches the consumer of a `WakingRing`; a type parameter, so a consumer without a wakeup costs nothing.
@usableFromInline
protocol ConsumerWakeup: Sendable {
    /// Producer, after a push; `count` reads how many are queued.
    func didPush(count: () -> Int)
}

extension Wakeup: ConsumerWakeup {
    /// Only on the transition it can wait for: a consumer with items queued waits for room downstream, not for input, and
    /// whoever frees that room wakes it. So a burst of pushes wakes it at most once.
    @inlinable
    func didPush(count: () -> Int) {
        signal { count() <= 1 }
    }
}

/// A consumer driven by vsync or the audio callback, which never waits for a push.
@usableFromInline
struct NoWakeup: ConsumerWakeup {
    @inlinable
    func didPush(count: () -> Int) {}
}

/// `SPSCRing` that wakes the consumer through `Consumer` and the producer by `RefillWakeup`.
@usableFromInline
struct WakingRing<Element, Consumer: ConsumerWakeup>: Sendable {
    @usableFromInline let ring: SPSCRing<Element>
    @usableFromInline let refill: RefillWakeup
    @usableFromInline let consumer: Consumer

    init(capacity: Int, lowWater: Int, producer: Wakeup, waitsWhenFull: Bool, consumer: Consumer) {
        ring = SPSCRing(capacity: capacity)
        refill = RefillWakeup(producer: producer, lowWater: lowWater, capacity: ring.capacity, waitsWhenFull: waitsWhenFull)
        self.consumer = consumer
    }

    @inlinable var capacity: Int { ring.capacity }
    /// Exact on the producer or consumer thread, a snapshot elsewhere.
    @inlinable var count: Int { ring.count }
    @inlinable var isEmpty: Bool { ring.isEmpty }
    @inlinable var isFull: Bool { ring.count >= ring.capacity }
    var lowWater: Int { refill.lowWater }

    // MARK: Producer

    /// Returns `false` if full.
    @inlinable
    @inline(__always)
    func push(_ element: consuming Element) -> Bool {
        guard ring.push(element) else { return false }
        consumer.didPush { ring.count }
        return true
    }

    // MARK: Consumer

    @inlinable
    @inline(__always)
    func peek(_ offset: Int = 0) -> Element? {
        ring.peek(offset)
    }

    @inlinable
    @inline(__always)
    func pop() -> Element? {
        // Not unwrapped: binding a frame adds a `CVPixelBuffer` retain and release.
        let element = ring.pop()
        if element != nil { didTake() }
        return element
    }

    @inlinable
    @inline(__always)
    func dropFirst() {
        if ring.dropFirst() { didTake() }
    }

    /// Consumer, after taking one item.
    @inlinable
    func didTake() {
        refill.didTake(1, remaining: ring.count)
    }

    /// Wakes the producer regardless of the level, e.g. after an item left it without reaching the ring.
    func wakeProducer() {
        refill.producer.signal()
    }

    /// Wakes the producer at or below the low water, e.g. after an item it counts toward the high water left elsewhere.
    func wakeProducerIfLow() {
        if ring.count <= refill.lowWater { refill.producer.signal() }
    }
}
