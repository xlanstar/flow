import FlowDiagnostics
import Synchronization

/// One connection's counters behind `DisplayConnection.statistics`: submissions, skips, GPU time, pass-count
/// consistency (docs/benchmark.md#pass-count), and zero-copy (docs/benchmark.md#zero-copy).
///
/// Lock-free; written on the Render thread and Metal feedback threads, readable from any thread.
final class MetalDisplayStatistics: Sendable {
    private let framesSubmitted = Atomic<UInt64>(0)
    private let passesEncoded = Atomic<UInt64>(0)
    private let framesRedrawn = Atomic<UInt64>(0)
    private let lastPassCount = Atomic<Int>(0)
    private let framesSkipped = Atomic<UInt64>(0)
    private let maxInFlight = Atomic<Int>(0)
    private let lastGPUTime = Atomic<UInt64>(0)
    private let totalGPUTime = Atomic<UInt64>(0)
    private let gpuFrames = Atomic<UInt64>(0)
    private let gpuErrors = Atomic<UInt64>(0)
    private let decodedSurfaces = Atomic<Int>(0)
    private let decodedSurfaceBytes = Atomic<Int>(0)
    private let maxDecodedSurfaces = Atomic<Int>(0)
    private let surfaceMismatches = Atomic<UInt64>(0)

    func snapshot() -> DisplayCounters {
        DisplayCounters(
            framesSubmitted: framesSubmitted.load(ordering: .relaxed),
            framesSkipped: framesSkipped.load(ordering: .relaxed),
            passesEncoded: passesEncoded.load(ordering: .relaxed),
            framesRedrawn: framesRedrawn.load(ordering: .relaxed),
            lastPassCount: lastPassCount.load(ordering: .relaxed),
            maxInFlight: maxInFlight.load(ordering: .relaxed),
            lastGPUTime: lastGPUTime.load(ordering: .relaxed),
            totalGPUTime: totalGPUTime.load(ordering: .relaxed),
            gpuFrames: gpuFrames.load(ordering: .relaxed),
            gpuErrors: gpuErrors.load(ordering: .relaxed),
            decodedSurfaces: decodedSurfaces.load(ordering: .relaxed),
            decodedSurfaceBytes: decodedSurfaceBytes.load(ordering: .relaxed),
            maxDecodedSurfaces: maxDecodedSurfaces.load(ordering: .relaxed),
            surfaceMismatches: surfaceMismatches.load(ordering: .relaxed)
        )
    }

    // Relaxed: counters order nothing; readers only need eventual values.

    /// `redraw`: the frame ran only `DisplayPlan.redrawPasses`.
    func recordSubmit(passes: Int, inFlight: Int, redraw: Bool = false) {
        framesSubmitted.wrappingAdd(1, ordering: .relaxed)
        if redraw { framesRedrawn.wrappingAdd(1, ordering: .relaxed) }
        passesEncoded.wrappingAdd(UInt64(passes), ordering: .relaxed)
        lastPassCount.store(passes, ordering: .relaxed)
        if inFlight > maxInFlight.load(ordering: .relaxed) {
            maxInFlight.store(inFlight, ordering: .relaxed)
        }
    }

    /// Render thread, when the texture cache changed.
    func recordDecodedSurfaces(_ count: Int, bytes: Int) {
        decodedSurfaces.store(count, ordering: .relaxed)
        decodedSurfaceBytes.store(bytes, ordering: .relaxed)
        if count > maxDecodedSurfaces.load(ordering: .relaxed) {
            maxDecodedSurfaces.store(count, ordering: .relaxed)
        }
    }

    func recordSurfaceMismatch() {
        surfaceMismatches.wrappingAdd(1, ordering: .relaxed)
    }

    func recordSkip() {
        framesSkipped.wrappingAdd(1, ordering: .relaxed)
    }

    func recordCompletion(gpuNanoseconds: UInt64, failed: Bool) {
        if failed {
            gpuErrors.wrappingAdd(1, ordering: .relaxed)
            return
        }
        lastGPUTime.store(gpuNanoseconds, ordering: .relaxed)
        totalGPUTime.wrappingAdd(gpuNanoseconds, ordering: .relaxed)
        gpuFrames.wrappingAdd(1, ordering: .relaxed)
    }
}
