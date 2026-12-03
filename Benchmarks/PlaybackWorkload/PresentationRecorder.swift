import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import Synchronization

/// Per-frame presentation times from `OffscreenSurface`'s handler, for GPU time percentiles and pacing.
///
/// One writer (the Metal feedback thread, serial per queue); read between windows. Storage is preallocated, so
/// recording never allocates.
// @unchecked Sendable: slots are written by one thread and read only below the released `count`.
final class PresentationRecorder: @unchecked Sendable {
    struct Sample {
        /// GPU completion.
        var presentedNanoseconds: UInt64
        /// Presentation time of the vsync that rendered it.
        var expectedNanoseconds: UInt64
        var ptsNanoseconds: Int64
        /// Seek generation; PTS are continuous only within one.
        var generation: UInt32
        var gpuNanoseconds: UInt64
    }

    /// Power of two; ample for minutes at 120 fps.
    static let capacity = 1 << 15

    private let storage: UnsafeMutablePointer<Sample>
    private let written = Atomic<Int>(0)
    private let firstPresentNanoseconds = Atomic<UInt64>(0)
    private let onFirstPresent: @Sendable () -> Void

    /// `onFirstPresent` runs once on the feedback thread, after `firstPresent` is set.
    init(onFirstPresent: @escaping @Sendable () -> Void) {
        self.onFirstPresent = onFirstPresent
        storage = .allocate(capacity: Self.capacity)
        storage.initialize(
            repeating: Sample(presentedNanoseconds: 0, expectedNanoseconds: 0, ptsNanoseconds: 0, generation: 0, gpuNanoseconds: 0),
            count: Self.capacity
        )
    }

    deinit {
        storage.deallocate()
    }

    /// Feedback thread.
    func record(_ presentation: OffscreenPresentation) {
        let index = written.load(ordering: .relaxed)
        let frame = presentation.frame
        storage[index & (Self.capacity - 1)] = Sample(
            presentedNanoseconds: frame.presentedTime.nanoseconds,
            expectedNanoseconds: frame.expectedTime.nanoseconds,
            ptsNanoseconds: frame.pts.nanoseconds,
            generation: frame.generation,
            gpuNanoseconds: presentation.gpuTime
        )
        written.store(index + 1, ordering: .releasing)
        if index == 0 {
            firstPresentNanoseconds.store(frame.presentedTime.nanoseconds, ordering: .releasing)
            onFirstPresent()
        }
    }

    /// Samples recorded so far; take before and after a window.
    var count: Int { written.load(ordering: .acquiring) }

    /// Host time of the first presented frame, or `nil` before it.
    var firstPresent: UInt64? {
        let value = firstPresentNanoseconds.load(ordering: .acquiring)
        return value == 0 ? nil : value
    }

    /// Copies samples `range` (indices from `count`); only the latest `capacity` are kept.
    func samples(_ range: Range<Int>) -> [Sample] {
        let end = min(range.upperBound, count)
        let start = max(range.lowerBound, end - Self.capacity)
        guard start < end else { return [] }
        return (start..<end).map { storage[$0 & (Self.capacity - 1)] }
    }
}
