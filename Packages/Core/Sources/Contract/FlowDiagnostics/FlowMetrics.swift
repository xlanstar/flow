#if Metrics
public import Synchronization
#endif

/// Zero-copy and pause counters (docs/benchmark.md#zero-copy, docs/benchmark.md#pause-first-frame-and-pacing).
///
/// Safe on any thread, including real-time threads: lock-free and allocation-free.
/// Without the `Metrics` trait every call compiles to nothing.
///
/// ```swift
/// FlowMetrics.increment(.gpuCopy)
/// let delta = FlowMetrics.snapshot() - baseline
/// ```
public enum FlowMetrics {
    /// A counted event.
    public enum Counter: String, CaseIterable, Sendable {
        /// `CVPixelBufferLockBaseAddress` call.
        case cpuPixelAccess
        /// Blit copy.
        case gpuCopy
        /// IOSurface, `CVPixelBuffer`, or `MTLTexture` creation.
        case surfaceAlloc
        /// Buffer pool miss.
        case poolMiss
        /// Command buffer commit.
        case commandBufferSubmit
    }

    /// Whether counters are compiled in.
    @inlinable
    public static var isEnabled: Bool {
        #if Metrics
        true
        #else
        false
        #endif
    }

    /// Adds `amount` to `counter`.
    @inlinable @inline(__always)
    public static func increment(_ counter: Counter, by amount: UInt64 = 1) {
        #if Metrics
        _counterStorage.add(amount, to: counter)
        #endif
    }

    /// Current values. Each counter is read independently, so take snapshots at steady state.
    public static func snapshot() -> CounterSnapshot {
        #if Metrics
        var result = CounterSnapshot.zero
        for counter in Counter.allCases {
            result[counter] = _counterStorage.load(counter)
        }
        return result
        #else
        return .zero
        #endif
    }

    /// Sets all counters to 0. Prefer snapshot differences when other code may be counting.
    public static func reset() {
        #if Metrics
        for counter in Counter.allCases {
            _counterStorage.store(0, to: counter)
        }
        #endif
    }
}

/// Counter values at one point in time; subtract two snapshots for an interval.
public struct CounterSnapshot: Sendable, Equatable {
    public var cpuPixelAccess: UInt64
    public var gpuCopy: UInt64
    public var surfaceAlloc: UInt64
    public var poolMiss: UInt64
    public var commandBufferSubmit: UInt64

    public static let zero = CounterSnapshot(
        cpuPixelAccess: 0, gpuCopy: 0, surfaceAlloc: 0, poolMiss: 0, commandBufferSubmit: 0
    )

    public init(
        cpuPixelAccess: UInt64, gpuCopy: UInt64, surfaceAlloc: UInt64, poolMiss: UInt64, commandBufferSubmit: UInt64
    ) {
        self.cpuPixelAccess = cpuPixelAccess
        self.gpuCopy = gpuCopy
        self.surfaceAlloc = surfaceAlloc
        self.poolMiss = poolMiss
        self.commandBufferSubmit = commandBufferSubmit
    }

    public subscript(counter: FlowMetrics.Counter) -> UInt64 {
        get {
            switch counter {
            case .cpuPixelAccess: cpuPixelAccess
            case .gpuCopy: gpuCopy
            case .surfaceAlloc: surfaceAlloc
            case .poolMiss: poolMiss
            case .commandBufferSubmit: commandBufferSubmit
            }
        }
        set {
            switch counter {
            case .cpuPixelAccess: cpuPixelAccess = newValue
            case .gpuCopy: gpuCopy = newValue
            case .surfaceAlloc: surfaceAlloc = newValue
            case .poolMiss: poolMiss = newValue
            case .commandBufferSubmit: commandBufferSubmit = newValue
            }
        }
    }

    /// Whether every counter is 0.
    public var isZero: Bool { self == .zero }

    /// Interval difference. Wraps instead of trapping if a `reset()` happened in between.
    public static func - (lhs: CounterSnapshot, rhs: CounterSnapshot) -> CounterSnapshot {
        var result = CounterSnapshot.zero
        for counter in FlowMetrics.Counter.allCases {
            result[counter] = lhs[counter] &- rhs[counter]
        }
        return result
    }
}

#if Metrics
@usableFromInline
let _counterStorage = _CounterStorage()

// Separate fields instead of an array: `Atomic` is noncopyable and the switch folds away for constant counters.
@usableFromInline
struct _CounterStorage: ~Copyable, Sendable {
    @usableFromInline let cpuPixelAccess = Atomic<UInt64>(0)
    @usableFromInline let gpuCopy = Atomic<UInt64>(0)
    @usableFromInline let surfaceAlloc = Atomic<UInt64>(0)
    @usableFromInline let poolMiss = Atomic<UInt64>(0)
    @usableFromInline let commandBufferSubmit = Atomic<UInt64>(0)

    @usableFromInline
    init() {}

    // Relaxed: counters order nothing; readers only need eventual totals.
    @inlinable @inline(__always)
    func add(_ amount: UInt64, to counter: FlowMetrics.Counter) {
        switch counter {
        case .cpuPixelAccess: cpuPixelAccess.wrappingAdd(amount, ordering: .relaxed)
        case .gpuCopy: gpuCopy.wrappingAdd(amount, ordering: .relaxed)
        case .surfaceAlloc: surfaceAlloc.wrappingAdd(amount, ordering: .relaxed)
        case .poolMiss: poolMiss.wrappingAdd(amount, ordering: .relaxed)
        case .commandBufferSubmit: commandBufferSubmit.wrappingAdd(amount, ordering: .relaxed)
        }
    }

    func load(_ counter: FlowMetrics.Counter) -> UInt64 {
        switch counter {
        case .cpuPixelAccess: cpuPixelAccess.load(ordering: .relaxed)
        case .gpuCopy: gpuCopy.load(ordering: .relaxed)
        case .surfaceAlloc: surfaceAlloc.load(ordering: .relaxed)
        case .poolMiss: poolMiss.load(ordering: .relaxed)
        case .commandBufferSubmit: commandBufferSubmit.load(ordering: .relaxed)
        }
    }

    func store(_ value: UInt64, to counter: FlowMetrics.Counter) {
        switch counter {
        case .cpuPixelAccess: cpuPixelAccess.store(value, ordering: .relaxed)
        case .gpuCopy: gpuCopy.store(value, ordering: .relaxed)
        case .surfaceAlloc: surfaceAlloc.store(value, ordering: .relaxed)
        case .poolMiss: poolMiss.store(value, ordering: .relaxed)
        case .commandBufferSubmit: commandBufferSubmit.store(value, ordering: .relaxed)
        }
    }
}
#endif
