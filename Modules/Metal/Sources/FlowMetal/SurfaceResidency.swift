import CoreVideo
import Metal

/// The textures one connection's frames sample, and their residency (docs/architecture/rendering.md#displayruntime):
/// the source and overlay texture caches, the residency set that holds them, the textures to remove from it once the
/// frames that used them complete, and the cache counters of `MetalDisplayStatistics`.
///
/// `FrameSubmitter` owns it and numbers the frames; `slot` is the frame slot that will hold what a lookup returns.
/// Render thread only after creation, but for `releaseIdle` once nothing draws; `deinit` after the GPU finished every
/// frame.
final class SurfaceResidency {
    /// Holds every cached texture, and the submitter's uniform ring; on the submitter's queue.
    let set: any MTLResidencySet
    private let statistics: MetalDisplayStatistics
    private let sources: SurfaceTextureCache<SourceTextures>
    private let overlays: SurfaceTextureCache<OverlayTexture>
    // Unchecked below: only one thread touches them at a time (see above), and a dynamic check would cost every frame.
    /// Per slot: textures dropped while it encoded, removed from `set` when its frame completes.
    @exclusivity(unchecked) private var retired: [[any MTLTexture]]
    @exclusivity(unchecked) private var changed = false
    /// Cache size last written to `statistics`.
    @exclusivity(unchecked) private var publishedSurfaceCount = 0
    @exclusivity(unchecked) private var publishedSurfaceBytes = 0

    /// Most textures one frame can drop: every cached one, plus a frame's own when the caches are full.
    private static let retiredCapacity = SourceTextures.cacheCapacity * SourceTextures.capacity + OverlayTexture.cacheCapacity
        + SourceTextures.capacity + 1

    init(device: any MTLDevice, label: String, slots: Int, statistics: MetalDisplayStatistics) throws(MetalError) {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        // Source planes, overlays, and the uniform ring; destinations are in the presenter's own set.
        descriptor.initialCapacity = SourceTextures.cacheCapacity * SourceTextures.capacity + OverlayTexture.cacheCapacity + 1
        guard let set = try? device.makeResidencySet(descriptor: descriptor) else { throw .commandQueueCreation }
        self.set = set
        self.statistics = statistics
        sources = SurfaceTextureCache(device: device)
        overlays = SurfaceTextureCache(device: device)
        retired = (0..<slots).map { _ in
            var textures: [any MTLTexture] = []
            textures.reserveCapacity(Self.retiredCapacity)
            return textures
        }
    }

    deinit {
        sources.removeAll { set.removeAllocation($0) }
        overlays.removeAll { set.removeAllocation($0) }
    }

    /// Number of surfaces with cached source textures.
    var cachedSurfaceCount: Int { sources.count }
    /// Source textures created since creation (cache misses × planes).
    var texturesCreated: Int { sources.texturesCreated }

    /// Source textures for `pixelBuffer`, sampled by frame `frame`, with frames through `completed` finished on the GPU;
    /// counts frames whose textures are not views of its IOSurface (docs/benchmark.md#zero-copy).
    func sourceTextures(for pixelBuffer: CVPixelBuffer, frame: UInt64, completed: UInt64, slot: Int) -> SourceTextures? {
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return nil }
        let found = sources.textures(
            for: pixelBuffer,
            frame: frame,
            completed: completed,
            created: { add($0) },
            evicted: { retired[slot].append($0) }
        )
        publishCacheSize()
        guard let (textures, isTransient) = found else { return nil }
        if !textures.areViews(of: surface) { statistics.recordSurfaceMismatch() }
        // Not cached: leaves the set with the slot.
        if isTransient { textures.forEach { retired[slot].append($0) } }
        return textures
    }

    /// The texture of overlay image `pixelBuffer`, as `sourceTextures`; `nil` if it is not an IOSurface-backed BGRA
    /// buffer.
    func overlayTexture(for pixelBuffer: CVPixelBuffer, frame: UInt64, completed: UInt64, slot: Int) -> OverlayTexture? {
        let found = overlays.textures(
            for: pixelBuffer,
            frame: frame,
            completed: completed,
            created: { add($0) },
            evicted: { retired[slot].append($0) }
        )
        guard let (texture, isTransient) = found else { return nil }
        if isTransient { retired[slot].append(texture.texture) }
        return texture
    }

    /// For a frame without an overlay: drops overlay textures that went unused, so their surfaces go back once
    /// subtitles are off. Only a count check while none are cached.
    func releaseIdleOverlays(frame: UInt64, completed: UInt64, slot: Int) {
        guard !overlays.isEmpty else { return }
        overlays.evictStale(frame: frame, completed: completed) { retired[slot].append($0) }
    }

    /// Control plane, once nothing draws: drops every cached texture no frame after `completed` reads, out of the set
    /// at once, so the surfaces they retain go back to their owners (a released decoder's pool is freed).
    func releaseIdle(completed: UInt64) {
        sources.evictCompleted(completed) { set.removeAllocation($0) }
        overlays.evictCompleted(completed) { set.removeAllocation($0) }
        changed = true
        commit()
        publishCacheSize()
    }

    /// `slot`'s frame completed: what it dropped leaves the set.
    func release(slot: Int) {
        guard !retired[slot].isEmpty else { return }
        for texture in retired[slot] {
            set.removeAllocation(texture)
        }
        retired[slot].removeAll(keepingCapacity: true)
        changed = true
    }

    /// Commits the set's changes, before a command buffer that may sample them is committed.
    func commit() {
        guard changed else { return }
        set.commit()
        changed = false
    }

    private func publishCacheSize() {
        guard sources.surfaceBytes != publishedSurfaceBytes || sources.count != publishedSurfaceCount else { return }
        publishedSurfaceBytes = sources.surfaceBytes
        publishedSurfaceCount = sources.count
        statistics.recordDecodedSurfaces(sources.count, bytes: sources.surfaceBytes)
    }

    private func add(_ texture: any MTLTexture) {
        set.addAllocation(texture)
        changed = true
    }
}
