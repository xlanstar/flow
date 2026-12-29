import FlowComponents
import FlowDiagnostics
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import os

/// Seek bar thumbnails (docs/architecture/engine.md#thumbnails), `PlayerAPI.thumbnail(at:maxSize:)`.
///
/// Runs a `ThumbnailWorker` on `Flow.Thumbnail`, a utility queue below the data plane, one job at a time; of the requests
/// waiting only the newest stays. Nothing exists until the first request, and the worker is released when idle.
@MainActor
final class ThumbnailService {
    /// A class: as a struct its value witnesses add to the binary.
    private final class Request: Sendable {
        let id: Int
        let time: MediaTime
        let key: ThumbnailCache.Key
        let continuation: CheckedContinuation<VideoThumbnail?, any Error>

        init(id: Int, time: MediaTime, key: ThumbnailCache.Key, continuation: CheckedContinuation<VideoThumbnail?, any Error>) {
            self.id = id
            self.time = time
            self.key = key
            self.continuation = continuation
        }
    }

    private let store: ComponentStore
    private let player: any PlayerAPI
    private let hostClock: any HostClock
    private let idleTimeout: Double
    private let queue = DispatchQueue(label: "Flow.Thumbnail", qos: .utility)
    /// The current media's URL and video format; `nil` without video.
    private var media: (url: URL, format: VideoFormat)?
    /// Bumped whenever `media` changes; a job of an older one is dropped.
    private var epoch = 0
    private var worker: ThumbnailWorker?
    private var running = false
    private var pending: Request?
    private var cache: ThumbnailCache
    private var nextID = 0
    private var idleTask: Task<Void, Never>?
    private var observers: [ObserverToken] = []

    /// A job runs; a request waits behind it. For tests.
    var requests: (running: Bool, waiting: Bool) { (running, pending != nil) }

    init(store: ComponentStore, player: any PlayerAPI, configuration: EngineConfiguration, hostClock: any HostClock) {
        self.store = store
        self.player = player
        self.hostClock = hostClock
        idleTimeout = configuration.thumbnailIdleTimeout
        cache = ThumbnailCache(byteLimit: configuration.thumbnailCacheBytes)
        observers = [
            player.observe(.windowThumbnails) { [weak self] enabled in
                if !enabled { self?.reset() }
            },
            // docs/architecture/modules.md#enabling-and-disabling: the worker's components are a snapshot of the store; the next
            // request opens the media again with those chosen now, and one in progress finishes with them.
            store.observe { [weak self] in self?.releaseWorker(cancelling: false) },
        ]
    }

    /// The media later requests read; `nil` when unloaded. Drops waiting requests, the cache, and the worker.
    func setMedia(_ url: URL?, format: VideoFormat?) {
        reset()
        epoch += 1
        if let url, let format { media = (url, format) } else { media = nil }
    }

    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail? {
        guard let media, player.value(of: .windowThumbnails), !maxSize.isEmpty else { return nil }
        let rotation = Rotation(degrees: player.value(of: .videoRotate)) ?? .none
        let display = media.format.geometry.rotated(by: rotation).displaySize(for: media.format.size)
        let fitted = DisplayGraph.letterbox(display, in: maxSize)
        let key = ThumbnailCache.Key(size: PixelSize(width: max(fitted.width, 1), height: max(fitted.height, 1)), rotation: rotation)
        cache.use(key)
        if let thumbnail = cache.thumbnail(requestedAt: time) { return thumbnail }
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueue(Request(id: id, time: time, key: key, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    // MARK: Jobs

    private func enqueue(_ request: Request) {
        idleTask?.cancel()
        idleTask = nil
        if running {
            pending?.continuation.resume(throwing: CancellationError())
            pending = request
        } else {
            start(request)
        }
    }

    /// A request that has not started; one in progress finishes and fills the cache.
    private func cancel(_ id: Int) {
        guard let request = pending, request.id == id else { return }
        pending = nil
        request.continuation.resume(throwing: CancellationError())
    }

    private func start(_ request: Request) {
        guard let media else {
            request.continuation.resume(returning: nil)
            return
        }
        let worker = worker ?? ThumbnailWorker(ThumbnailWorker.Source(
            url: media.url,
            mediaSources: store.mediaSourceFactories,
            demuxers: store.demuxerFactories,
            videoDecoders: store.videoDecoderFactories,
            imageRuntimes: store.imageRuntimes
        ))
        self.worker = worker
        running = true
        let job = ThumbnailWorker.Job(time: request.time, size: request.key.size, rotation: request.key.rotation, cached: cache.keyframes)
        let epoch = epoch
        queue.async { [weak self] in
            let interval = FlowSignpost.beginControl(FlowSignpost.thumbnail)
            let result = Result { try worker.run(job) }
            FlowSignpost.endControl(FlowSignpost.thumbnail, interval)
            Task { @MainActor in
                guard let self else {
                    request.continuation.resume(returning: nil)
                    return
                }
                self.finish(request, result, worker: worker, epoch: epoch)
            }
        }
    }

    private func finish(
        _ request: Request,
        _ result: Result<ThumbnailWorker.Output?, any Error>,
        worker: ThumbnailWorker,
        epoch: Int
    ) {
        running = false
        var thumbnail: VideoThumbnail?
        if epoch == self.epoch {
            switch result {
            case .success(.rendered(let image, let keyframe)?):
                let rendered = VideoThumbnail(time: keyframe, size: image.size, contents: image.contents)
                if cache.key == request.key { cache.insert(rendered, byteCount: image.byteCount, requestedAt: request.time) }
                thumbnail = rendered
            case .success(.cached(let keyframe)?):
                thumbnail = cache.thumbnail(keyframe: keyframe, requestedAt: request.time)
            case .success(nil):
                break
            case .failure(let error) where worker === self.worker:
                FlowLog.engine.failure(.error, "thumbnail failed", error)
                // Opened again by the next request, e.g. after the decoder lost its session.
                releaseWorker()
            case .failure:
                // The worker was released, and cancelled, while the job ran.
                break
            }
        }
        request.continuation.resume(returning: thumbnail)
        if let next = pending {
            pending = nil
            start(next)
        } else {
            scheduleRelease()
        }
    }

    // MARK: Release

    /// Waiting requests get `nil`; the worker is released on `Flow.Thumbnail` after any job in progress.
    private func reset() {
        pending?.continuation.resume(returning: nil)
        pending = nil
        cache.removeAll()
        idleTask?.cancel()
        idleTask = nil
        releaseWorker()
    }

    /// `cancelling`: a job in progress stops reading, so the next media's jobs do not wait behind stalled I/O.
    private func releaseWorker(cancelling: Bool = true) {
        guard let worker else { return }
        self.worker = nil
        if cancelling { worker.cancel() }
        // Component teardown may block (decoder sessions, files), so it runs where they were used.
        queue.async { worker.close() }
    }

    private func scheduleRelease() {
        let deadline = hostClock.now().advanced(by: Int64(idleTimeout * 1e9))
        idleTask = Task { [weak self, hostClock] in
            try? await hostClock.sleep(until: deadline)
            guard !Task.isCancelled, let self, !running else { return }
            releaseWorker()
        }
    }
}
