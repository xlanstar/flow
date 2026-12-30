import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import IOSurface
import Metal

/// Textures that view one IOSurface (zero-copy), made and kept by `SurfaceTextureCache`.
protocol SurfaceTextures {
    /// Entries of a cache made without a capacity: above the surfaces of this kind alive at once, so the steady state
    /// never thrashes.
    static var cacheCapacity: Int { get }
    /// Entries unused for this many frames are dropped, which releases surfaces of a replaced pool.
    static var staleAfter: UInt64 { get }
    /// Reused for every texture a cache makes; `make` sets what varies.
    static func makeDescriptor() -> MTLTextureDescriptor
    /// Views of `surface`, the IOSurface of `pixelBuffer`; `nil` for a layout this kind does not sample, or if Metal
    /// cannot make one. Not counted in `FlowMetrics`.
    static func make(
        _ surface: IOSurfaceRef,
        of pixelBuffer: CVPixelBuffer,
        device: any MTLDevice,
        descriptor: MTLTextureDescriptor
    ) -> Self?
    /// Textures made.
    var count: Int { get }
    func forEach(_ body: (any MTLTexture) -> Void)
}

/// Plane textures of one decoded picture, sampled directly from its IOSurface; plane `i` binds to
/// `FLOW_TEXTURE_PLANE0 + i`.
struct SourceTextures: SurfaceTextures {
    /// Most planes of any `VideoPixelFormat.PlaneLayout`.
    static let capacity = 3
    /// Above the surfaces of a Frame Graph that interpolates to 120 fps, which the display draws in turn, so with too few
    /// entries every lookup of a pool would miss: the frames from its read-ahead to the display
    /// (docs/architecture/engine.md#frame-budget), some of them the decoder's own, passed on, and with those all the
    /// others of the decoder's pool. From 24 fps that is 70 with VideoToolbox and 75 with libavcodec (measured); wider
    /// windows and more reference frames add to it. Also above the surface count of a VideoToolbox pool (DPB plus queued
    /// output).
    static let cacheCapacity = 112
    /// Above the frames until a decoder's surface comes back to the display when only one in several is the decoder's: at
    /// 120 fps from 24, five times the surfaces of its pool.
    static let staleAfter: UInt64 = 256

    // Fields, not an InlineArray, and one-byte scalars: the cache returns this every frame, and four words come back
    // in registers and copy inline (an InlineArray of references copies through its value witnesses).
    private let plane0: any MTLTexture
    private let plane1: (any MTLTexture)?
    private let plane2: (any MTLTexture)?
    let format: VideoPixelFormat
    private let planeCount: UInt8

    var count: Int { Int(planeCount) }

    /// `plane` below `count`.
    subscript(plane: Int) -> any MTLTexture {
        switch plane {
        case 0: plane0
        case 1: plane1.unsafelyUnwrapped
        default: plane2.unsafelyUnwrapped
        }
    }

    func size(ofPlane plane: Int) -> PixelSize {
        let texture = self[plane]
        return PixelSize(width: texture.width, height: texture.height)
    }

    func forEach(_ body: (any MTLTexture) -> Void) {
        for plane in 0..<count {
            body(self[plane])
        }
    }

    static func makeDescriptor() -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return descriptor
    }

    /// Every plane of `pixelBuffer`, in its `VideoPixelFormat`.
    static func make(_ surface: IOSurfaceRef, of pixelBuffer: CVPixelBuffer, device: any MTLDevice, descriptor: MTLTextureDescriptor) -> Self? {
        guard let format = VideoPixelFormat(cvPixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer)) else { return nil }
        // One-plane layouts are non-planar buffers (`L008`): zero planes, and plane 0 of the surface is the image.
        let planar = CVPixelBufferIsPlanar(pixelBuffer)
        func makePlane(_ plane: Int) -> (any MTLTexture)? {
            let components = format.planeLayout.components(ofPlane: plane)
            guard let pixelFormat = MTLPixelFormat(components: components, bytes: format.bytesPerSample) else { return nil }
            descriptor.pixelFormat = pixelFormat
            descriptor.width = planar ? CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) : CVPixelBufferGetWidth(pixelBuffer)
            descriptor.height = planar ? CVPixelBufferGetHeightOfPlane(pixelBuffer, plane) : CVPixelBufferGetHeight(pixelBuffer)
            return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane)
        }

        let count = format.planeLayout.planeCount
        let planes = planar ? CVPixelBufferGetPlaneCount(pixelBuffer) : 1
        guard count <= capacity, planes == count, let plane0 = makePlane(0) else { return nil }
        let plane1 = count > 1 ? makePlane(1) : nil
        let plane2 = count > 2 ? makePlane(2) : nil
        guard (plane1 != nil) == (count > 1), (plane2 != nil) == (count > 2) else { return nil }
        return Self(plane0: plane0, plane1: plane1, plane2: plane2, format: format, planeCount: UInt8(count))
    }

    /// Whether every plane is a view of `surface` (identity check, docs/benchmark.md#zero-copy).
    func areViews(of surface: IOSurfaceRef) -> Bool {
        for plane in 0..<count where self[plane].iosurface !== surface {
            return false
        }
        return true
    }
}

extension SourceTextures {
    /// `planes` of a picture in `format`, one per plane of its layout, e.g. textures of the runtime's own.
    init(_ planes: [any MTLTexture], format: VideoPixelFormat) {
        precondition(planes.count == format.planeLayout.planeCount, "one texture per plane")
        self.init(
            plane0: planes[0],
            plane1: planes.count > 1 ? planes[1] : nil,
            plane2: planes.count > 2 ? planes[2] : nil,
            format: format,
            planeCount: UInt8(planes.count)
        )
    }
}

/// The texture of an overlay image (`OverlayFrame.image`, BGRA).
struct OverlayTexture: SurfaceTextures {
    /// Above the overlays alive at once: the overlay queue, the one shown, and those in flight.
    static let cacheCapacity = 16
    // Overlays come from a subtitle renderer's pools; also drops their surfaces after subtitles are turned off.
    static let staleAfter: UInt64 = 256

    let texture: any MTLTexture

    var count: Int { 1 }

    func forEach(_ body: (any MTLTexture) -> Void) {
        body(texture)
    }

    static func makeDescriptor() -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = .bgra8Unorm
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        return descriptor
    }

    static func make(_ surface: IOSurfaceRef, of pixelBuffer: CVPixelBuffer, device: any MTLDevice, descriptor: MTLTextureDescriptor) -> Self? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA, !CVPixelBufferIsPlanar(pixelBuffer) else {
            return nil
        }
        descriptor.width = CVPixelBufferGetWidth(pixelBuffer)
        descriptor.height = CVPixelBufferGetHeight(pixelBuffer)
        return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0).map(Self.init)
    }
}

extension MTLPixelFormat {
    /// Unsigned normalized format with `components` channels of `bytes` bytes each; `nil` if Metal has none.
    init?(components: Int, bytes: Int) {
        switch (components, bytes) {
        case (1, 1): self = .r8Unorm
        case (2, 1): self = .rg8Unorm
        case (4, 1): self = .rgba8Unorm
        case (1, 2): self = .r16Unorm
        case (2, 2): self = .rg16Unorm
        case (4, 2): self = .rgba16Unorm
        default: return nil
        }
    }
}

/// IOSurface ID → its `Textures`, least recently used first out.
///
/// Decoders and subtitle renderers recycle a few surfaces from their pools, so steady-state playback creates no
/// textures. Chosen over `CVMetalTextureCache`, which allocates a `CVMetalTexture` per frame and needs periodic flushes;
/// here a hit is a short linear scan with no allocation. Each entry retains its surface, so its ID stays unique.
///
/// Render thread only. `FlowMetrics`: `surfaceAlloc` per `MTLTexture` created; `poolMiss` per lookup that found no entry
/// (a surface seen for the first time or after eviction).
final class SurfaceTextureCache<Textures: SurfaceTextures> {
    // Values in one buffer, so a lookup scans contiguous memory rather than an object per entry. Fields are ordered to
    // pack (56 bytes for `SourceTextures`, 40 for `OverlayTexture`).
    private struct Entry {
        var surface: IOSurfaceRef?
        var allocSize = 0
        /// Frame number of the last frame that sampled it.
        var lastUse: UInt64 = 0
        /// Set whenever `surface` is.
        var textures: Textures?
        var surfaceID: IOSurfaceID = 0
    }

    private let device: any MTLDevice
    private let entries: UnsafeMutableBufferPointer<Entry>
    private let descriptor: MTLTextureDescriptor

    /// - Parameters:
    ///   - capacity: Entries; above the surfaces used in turn, or every lookup misses.
    ///   - usage: Of the textures it makes, in place of `Textures.makeDescriptor()`'s, e.g. for planes the GPU writes.
    init(device: any MTLDevice, capacity: Int = Textures.cacheCapacity, usage: MTLTextureUsage? = nil) {
        self.device = device
        entries = .allocate(capacity: capacity)
        entries.initialize(repeating: Entry())
        descriptor = Textures.makeDescriptor()
        if let usage { descriptor.usage = usage }
    }

    deinit {
        entries.deinitialize()
        entries.deallocate()
    }

    // Unchecked below: Render thread only, and a dynamic check would cost every frame.
    /// Surfaces with cached textures; each is retained, so held in memory.
    @exclusivity(unchecked) private(set) var count = 0
    var isEmpty: Bool { count == 0 }
    /// `IOSurfaceGetAllocSize` summed over the cached surfaces, each once (unlike `MTLDevice.currentAllocatedSize`,
    /// which charges the whole surface to every plane texture).
    @exclusivity(unchecked) private(set) var surfaceBytes = 0
    /// Textures created so far; also counted by `FlowMetrics.surfaceAlloc` when the `Metrics` trait is on.
    @exclusivity(unchecked) private(set) var texturesCreated = 0

    /// Textures of `pixelBuffer`'s IOSurface, used by frame `frame`, and whether they are not cached (every entry is in
    /// flight), so the caller keeps them alive instead. `nil` if it is not IOSurface-backed, or as in `Textures.make`.
    ///
    /// - Parameters:
    ///   - completed: Last frame number the GPU finished; only entries no in-flight frame uses are evicted.
    ///   - created: Called with each new texture (to make it resident).
    ///   - evicted: Called with each dropped texture (to remove from residency once `frame` completes).
    func textures(
        for pixelBuffer: CVPixelBuffer,
        frame: UInt64,
        completed: UInt64,
        created: (any MTLTexture) -> Void,
        evicted: (any MTLTexture) -> Void
    ) -> (textures: Textures, isTransient: Bool)? {
        guard let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else { return nil }
        if frame % Textures.staleAfter == 0 { evictStale(frame: frame, completed: completed, evicted: evicted) }
        let surfaceID = IOSurfaceGetID(surface)
        // Indexed, not iterated: an entry copied out would retain its surface and textures.
        for index in entries.indices where entries[index].surfaceID == surfaceID && entries[index].surface === surface {
            entries[index].lastUse = frame
            return (entries[index].textures.unsafelyUnwrapped, false)
        }

        FlowMetrics.increment(.poolMiss)
        guard let textures = Textures.make(surface, of: pixelBuffer, device: device, descriptor: descriptor) else { return nil }
        FlowMetrics.increment(.surfaceAlloc, by: UInt64(textures.count))
        texturesCreated += textures.count
        textures.forEach(created)

        guard let victim = victim(completed: completed) else { return (textures, true) }
        clear(victim, evicted: evicted)
        let allocSize = IOSurfaceGetAllocSize(surface)
        entries[victim] = Entry(surface: surface, allocSize: allocSize, lastUse: frame, textures: textures, surfaceID: surfaceID)
        count += 1
        surfaceBytes += allocSize
        return (textures, false)
    }

    /// Drops entries unused for `staleAfter` frames that no frame in flight reads.
    // Also periodic, so surfaces of a replaced pool are released even when the new pool fits in the free entries.
    func evictStale(frame: UInt64, completed: UInt64, evicted: (any MTLTexture) -> Void) {
        for index in entries.indices {
            let lastUse = entries[index].lastUse
            if entries[index].surface != nil, lastUse + Textures.staleAfter <= frame, lastUse <= completed {
                clear(index, evicted: evicted)
            }
        }
    }

    /// Drops every entry no frame after `completed` reads, e.g. once nothing draws.
    func evictCompleted(_ completed: UInt64, evicted: (any MTLTexture) -> Void) {
        for index in entries.indices where entries[index].surface != nil && entries[index].lastUse <= completed {
            clear(index, evicted: evicted)
        }
    }

    /// Drops every entry, e.g. before teardown; `evicted` receives each texture.
    func removeAll(evicted: (any MTLTexture) -> Void) {
        for index in entries.indices { clear(index, evicted: evicted) }
    }

    /// An empty entry, else the least recently used one the GPU no longer reads.
    private func victim(completed: UInt64) -> Int? {
        var best: Int?
        var bestUse = UInt64.max
        for index in entries.indices {
            if entries[index].surface == nil { return index }
            let lastUse = entries[index].lastUse
            if lastUse <= completed, lastUse < bestUse {
                best = index
                bestUse = lastUse
            }
        }
        return best
    }

    private func clear(_ index: Int, evicted: (any MTLTexture) -> Void) {
        entries[index].textures?.forEach(evicted)
        if entries[index].surface != nil {
            count -= 1
            surfaceBytes -= entries[index].allocSize
        }
        entries[index] = Entry()
    }
}
