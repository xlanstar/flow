public import FlowMedia
public import FlowModuleAPI
import Synchronization

/// What each drawable shows, so `addPresentedHandler` callbacks can report `PresentedFrame`s.
///
/// The Render thread writes a record before present; Metal's presentation thread reads it. Lock-free, allocation-free.
@_spi(Benchmark) public final class PresentationLog: Sendable {
    /// Above the drawables `CAMetalDisplayLink` keeps (5 at 120 Hz; a presented handler arrives at most 5 records
    /// later), so a record outlives its drawable's presentation.
    static let capacity = 8

    private final class Record: Sendable {
        /// Published last with release ordering; `-1` while unused.
        let drawableID = Atomic<Int>(-1)
        let ptsValue = Atomic<Int64>(0)
        let ptsTimescale = Atomic<Int32>(1)
        let generation = Atomic<UInt32>(0)
        let expectedTime = Atomic<UInt64>(0)
    }

    private let records: [Record]
    private let next = Atomic<Int>(0)
    private let client: any PresenterClient

    public init(client: any PresenterClient) {
        self.client = client
        records = (0..<Self.capacity).map { _ in Record() }
    }

    /// Render thread.
    public func record(drawableID: Int, frame: VideoFrame, expectedTime: HostTime) {
        let index = next.load(ordering: .relaxed)
        next.store((index + 1) % Self.capacity, ordering: .relaxed)
        let record = records[index]
        record.drawableID.store(-1, ordering: .relaxed)
        record.ptsValue.store(frame.pts.value, ordering: .relaxed)
        record.ptsTimescale.store(frame.pts.timescale, ordering: .relaxed)
        record.generation.store(frame.generation, ordering: .relaxed)
        record.expectedTime.store(expectedTime.nanoseconds, ordering: .relaxed)
        record.drawableID.store(drawableID, ordering: .releasing)
    }

    /// Any thread (Metal presentation callback). `presentedTime` (`CACurrentMediaTime` seconds) 0 means the drawable
    /// was dropped, or its presentation went unreported (`MetalLayerPresenter.primeLayer`); nothing is reported.
    public func presented(drawableID: Int, presentedTime: Double) {
        guard presentedTime > 0,
              let record = records.first(where: { $0.drawableID.load(ordering: .acquiring) == drawableID }) else { return }
        let frame = PresentedFrame(
            pts: MediaTime(value: record.ptsValue.load(ordering: .relaxed), timescale: record.ptsTimescale.load(ordering: .relaxed)),
            generation: record.generation.load(ordering: .relaxed),
            expectedTime: HostTime(nanoseconds: record.expectedTime.load(ordering: .relaxed)),
            presentedTime: HostTime(seconds: presentedTime)
        )
        client.frameDidPresent(frame)
    }
}
