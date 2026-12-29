import FlowMedia
public import Synchronization

/// A seek generation (docs/architecture/engine.md#state-machine-and-seeking), or another counter that only grows (the overlay
/// queue's serial). It wraps around, so only generations within 2³¹ of each other are ordered.
@_spi(Benchmark) public struct Generation: Hashable, Sendable, ExpressibleByIntegerLiteral {
    /// As carried by `Packet.generation` and `VideoFrame.generation`.
    public let rawValue: UInt32

    @inlinable
    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
    }

    @inlinable
    public init(integerLiteral value: UInt32) {
        rawValue = value
    }

    var next: Generation { Generation(rawValue &+ 1) }

    /// Started before `other`, across wraparound.
    @inlinable
    public func isOlder(than other: Generation) -> Bool {
        Int32(bitPattern: rawValue &- other.rawValue) < 0
    }
}

/// A fact about one generation, stored as the generation it holds for, so a seek invalidates it without a reset. One
/// writer, or `setIfNewer` from several; setting it publishes what the writer did before.
@_spi(Benchmark) public struct GenerationFlag: ~Copyable, Sendable {
    private let raw = Atomic<UInt32>(0)

    init() {}

    func set(_ generation: Generation) {
        raw.store(generation.rawValue, ordering: .releasing)
    }

    /// For a flag several threads set: a late write for an older generation does not replace a newer one.
    func setIfNewer(_ generation: Generation) {
        var current = raw.load(ordering: .relaxed)
        while Generation(current).isOlder(than: generation) {
            let (exchanged, original) = raw.compareExchange(expected: current, desired: generation.rawValue, ordering: .releasing)
            if exchanged { return }
            current = original
        }
    }

    func isSet(for generation: Generation) -> Bool {
        raw.load(ordering: .acquiring) == generation.rawValue
    }
}

/// Which frame a seek shows first, and where its clock starts (docs/architecture/engine.md#frame-stepping).
enum SeekLanding: UInt8, Sendable {
    /// The demuxer's keyframe; the clock starts at it.
    case keyframe
    /// The frame at the target; the clock starts at the target.
    case exact
    /// The last frame before the target, or the frame at it if none is (`frame-step -1`); the clock starts at its PTS.
    case frameBefore
    /// The first frame after the target, or the last frame if none is (`frame-step`); the clock starts at its PTS.
    case frameAfter

    init(_ mode: SeekMode) {
        self = mode == .exact ? .exact : .keyframe
    }

    /// What `Demuxer.seek` gets; the core skips to the frame itself for all but `keyframe`.
    var demuxMode: SeekMode { self == .keyframe ? .keyframe : .exact }

    /// Where `Demuxer.seek` goes for `target`: for `frameBefore` just before it, so a keyframe at the target makes the
    /// demuxer start from the one before.
    func demuxTarget(_ target: MediaTime) -> MediaTime {
        self == .frameBefore ? max(target - MediaTime(nanoseconds: 1), .zero) : target
    }

    /// Whether the clock starts at the target rather than at the first frame shown.
    var clockStartsAtTarget: Bool { self == .exact }

    /// Whether `SeekLandingFilter` compares frames with the target; a keyframe seek shows the first frame decoded.
    var selectsFrame: Bool { self != .keyframe }

    /// `SeekLandingFilter` holds a frame at `pts` instead of queueing it: it lies before the frame to show, which it may be
    /// if no later one qualifies.
    @inline(__always)
    func holds(_ pts: Int64, target: Int64) -> Bool {
        switch self {
        case .keyframe: false
        case .exact, .frameBefore: pts < target
        case .frameAfter: pts <= target
        }
    }

    /// Whether the held frame is shown before the first frame not held, at `pts`.
    @inline(__always)
    func showsHeld(before pts: Int64, target: Int64) -> Bool {
        switch self {
        case .keyframe, .frameAfter: false
        // The held frame still shows at the target unless a frame starts there.
        case .exact: pts > target
        case .frameBefore: true
        }
    }
}

/// The current seek, published at once so a thread never pairs a generation with another seek's target.
@_spi(Benchmark) public struct SeekEpoch: Sendable, Equatable {
    var generation: Generation
    /// Nanoseconds.
    var target: Int64
    var landing: SeekLanding

    static let initial = SeekEpoch(generation: 1, target: 0, landing: .keyframe)
}

/// `SeekEpoch` in one atomic: lock-free loads on every thread, one writer (the control plane).
struct AtomicSeekEpoch: ~Copyable, Sendable {
    private static let landingShift: UInt = 32
    private let words: Atomic<WordPair>

    init(_ epoch: SeekEpoch) {
        words = Atomic(Self.encode(epoch))
    }

    @inline(__always)
    func load() -> SeekEpoch {
        let words = words.load(ordering: .acquiring)
        return SeekEpoch(
            generation: Generation(UInt32(truncatingIfNeeded: words.second)),
            target: Int64(bitPattern: UInt64(words.first)),
            landing: SeekLanding(rawValue: UInt8(truncatingIfNeeded: words.second >> Self.landingShift)) ?? .keyframe
        )
    }

    func store(_ epoch: SeekEpoch) {
        words.store(Self.encode(epoch), ordering: .releasing)
    }

    private static func encode(_ epoch: SeekEpoch) -> WordPair {
        WordPair(
            first: UInt(UInt64(bitPattern: epoch.target)),
            second: UInt(epoch.generation.rawValue) | UInt(epoch.landing.rawValue) << landingShift
        )
    }
}

/// A frame's PTS (nanoseconds) and its generation in one atomic, so a reader never pairs one with another frame's. One
/// writer; lock- and allocation-free.
struct AtomicFrameTime: ~Copyable, Sendable {
    private let words = Atomic(WordPair(first: 0, second: 0))

    init() {}

    @inline(__always)
    func store(_ pts: Int64, generation: Generation) {
        words.store(WordPair(first: UInt(UInt64(bitPattern: pts)), second: UInt(generation.rawValue)), ordering: .releasing)
    }

    /// The last stored; generation 0, which no seek has, before the first.
    func load() -> (generation: Generation, pts: Int64) {
        let words = words.load(ordering: .acquiring)
        return (Generation(UInt32(truncatingIfNeeded: words.second)), Int64(bitPattern: UInt64(words.first)))
    }

    /// The PTS if the last one stored is of `generation`.
    func pts(in generation: Generation) -> Int64? {
        let stored = load()
        return stored.generation == generation ? stored.pts : nil
    }
}
