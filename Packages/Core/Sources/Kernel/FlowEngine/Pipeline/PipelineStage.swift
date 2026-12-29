import Foundation

/// A part of a `MediaPipeline` with its own data-plane thread (docs/architecture/engine.md#thread-model): Demux and each
/// track's decoding; the Frame Graph is to be another. Control plane: `MediaPipeline` starts every stage once built and
/// stops them together.
protocol PipelineStage: AnyObject {
    /// Kernel id of its thread, for CPU sampling; `nil` while none runs.
    var threadID: UInt64? { get }
    func start()
    /// After `PlaybackAtomics.stopping` is set: makes its thread exit without waiting for it.
    func requestStop()
    /// Returns once its thread has exited; its data-plane objects are then released on the control plane.
    nonisolated(nonsending) func join() async
}

/// The Demux thread of one media.
final class DemuxStage: PipelineStage {
    private let worker: DemuxWorker
    private var thread: DataThread?

    init(_ worker: DemuxWorker) {
        self.worker = worker
    }

    var threadID: UInt64? { thread?.threadID }

    func start() {
        thread = DataThread(name: "Flow.Demux", qualityOfService: .userInitiated) { [worker] in worker.run() }
        thread?.start()
    }

    /// Also cancels the media source, so a read stalled on I/O returns.
    func requestStop() {
        worker.requestStop()
    }

    nonisolated(nonsending) func join() async {
        await thread?.join()
    }

    /// Store the new generation in `PlaybackAtomics` before calling.
    func requestSeek(_ seek: DemuxWorker.DemuxSeek) {
        worker.requestSeek(seek)
    }

    /// docs/architecture/subtitles.md#track-selection.
    func requestRoute(_ route: DemuxWorker.SubtitleRoute) {
        worker.requestRoute(route)
    }
}
