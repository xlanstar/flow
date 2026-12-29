import Synchronization

/// Forward frame steps of the current generation (docs/architecture/engine.md#frame-stepping): the control plane counts those
/// requested, the Render thread those done. Each count is stored with its generation in one atomic, so a seek cancels
/// the steps without a reset; counts wrap, compared like `Generation`. Lock- and allocation-free.
struct FrameSteps: ~Copyable, Sendable {
    /// Steps waiting at most: the one in progress and one more, so a held key builds no backlog and releasing it does not
    /// step further than one frame.
    static let maxPending: UInt32 = 2

    /// Control plane.
    private let requested = Atomic<UInt64>(0)
    /// Render thread.
    private let done = Atomic<UInt64>(0)

    init() {}

    // MARK: Control plane

    /// One more step in `generation`, unless `maxPending` already wait.
    func request(in generation: Generation) {
        let done = done(in: generation)
        let requested = Self.count(requested.load(ordering: .relaxed), in: generation) ?? done
        let pending = Int32(bitPattern: requested &- done)
        let next = pending < 0 ? done &+ 1 : requested &+ (pending < Int32(Self.maxPending) ? 1 : 0)
        self.requested.store(Self.encode(next, generation), ordering: .releasing)
    }

    /// Drops the steps not taken yet; one the Render thread is taking now still completes. Returns the steps requested in
    /// `generation` before.
    @discardableResult
    func cancel(in generation: Generation) -> UInt32 {
        let done = done(in: generation)
        // Only the control plane writes it, so no request comes between this read and the store.
        let requested = Self.count(requested.load(ordering: .relaxed), in: generation) ?? done
        self.requested.store(Self.encode(done, generation), ordering: .releasing)
        return requested
    }

    /// Steps requested in `generation` and not done.
    func pending(in generation: Generation) -> Int {
        guard let requested = Self.count(requested.load(ordering: .acquiring), in: generation) else { return 0 }
        return max(Int(Int32(bitPattern: requested &- done(in: generation))), 0)
    }

    /// Steps done in `generation`.
    func done(in generation: Generation) -> UInt32 {
        Self.count(done.load(ordering: .acquiring), in: generation) ?? 0
    }

    // MARK: Render thread

    /// Whether a step of `generation` waits beyond the `done` already taken.
    @inline(__always)
    func isPending(after done: UInt32, in generation: Generation) -> Bool {
        guard let requested = Self.count(requested.load(ordering: .acquiring), in: generation) else { return false }
        return Int32(bitPattern: requested &- done) > 0
    }

    /// `count` steps of `generation` are done; publishes what the step wrote before (the clock, the frame shown).
    func didStep(_ count: UInt32, in generation: Generation) {
        done.store(Self.encode(count, generation), ordering: .releasing)
    }

    // MARK: Encoding

    private static func encode(_ count: UInt32, _ generation: Generation) -> UInt64 {
        UInt64(generation.rawValue) << 32 | UInt64(count)
    }

    @inline(__always)
    private static func count(_ bits: UInt64, in generation: Generation) -> UInt32? {
        UInt32(truncatingIfNeeded: bits >> 32) == generation.rawValue ? UInt32(truncatingIfNeeded: bits) : nil
    }
}
