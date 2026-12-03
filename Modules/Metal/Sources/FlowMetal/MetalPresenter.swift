import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import IOSurface
import Metal
import QuartzCore
import Synchronization

/// Where a frame is drawn this vsync.
struct RenderDestination {
    let texture: any MTLTexture
    /// Presented after the frame renders; `nil` for offscreen presenters.
    let drawable: (any CAMetalDrawable)?
}

/// A presenter `Metal4DisplayRuntime` can draw into: it provides a destination each vsync and reports presentation;
/// the GPU resources that draw belong to the runtime's `Metal4DisplayConnection`. Implementations:
/// `MetalLayerPresenter`, `OffscreenPresenter`.
protocol MetalPresenter: Presenter {
    /// Metal feedback thread, once per committed frame in commit order; `nil` when not needed, so that GPU time is
    /// sampled instead (`GPUTimingSampler`). Must not block or retain the presenter.
    var frameCompletion: FrameSubmitter.Completion? { get }
    /// Control plane, when a connection is made: draw with `device`. Returns the residency set of the destinations
    /// (e.g. `CAMetalLayer.residencySet`), which the connection adds to its queue.
    func prepare(device: any MTLDevice) throws(MetalError) -> any MTLResidencySet
    /// Render thread. Destination for this vsync; `nil` skips the frame.
    func currentDestination() -> RenderDestination?
    /// Render thread, right before `destination` is committed with `frame`.
    func willCommit(_ destination: RenderDestination, frame: VideoFrame, at time: HostTime)
}

/// A frame counter shared with a Metal feedback handler.
final class CompletionCount: Sendable {
    let value = Atomic<UInt64>(0)
}

/// IOSurface-backed render targets, the offscreen stand-in for drawables.
enum SurfaceTexture {
    /// `counted`: in `FlowMetrics.surfaceAlloc`, which measures playback.
    static func makeSurface(size: PixelSize, pixelFormat: DisplayPixelFormat, counted: Bool = true) throws(MetalError) -> IOSurfaceRef {
        let fourCC: OSType = switch pixelFormat {
        case .bgra8Unorm: kCVPixelFormatType_32BGRA
        // The tag CAMetalLayer gives its rgb10a2Unorm drawables; CoreVideo has no type for this layout.
        case .rgb10a2Unorm: kCVPixelFormatType_30RGB
        case .bgr10a2Unorm: kCVPixelFormatType_ARGB2101010LEPacked
        case .rgba16Float: kCVPixelFormatType_64RGBAHalf
        }
        let properties: [IOSurfacePropertyKey: any Sendable] = [
            .width: size.width,
            .height: size.height,
            .bytesPerElement: pixelFormat.bytesPerPixel,
            .pixelFormat: fourCC,
        ]
        guard let surface = IOSurface(properties: properties) else { throw .surfaceCreation }
        if counted { FlowMetrics.increment(.surfaceAlloc) }
        return surface
    }

    static func makeTexture(
        device: any MTLDevice,
        surface: IOSurfaceRef,
        size: PixelSize,
        pixelFormat: DisplayPixelFormat,
        counted: Bool = true
    ) throws(MetalError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MTLPixelFormat(pixelFormat),
            width: size.width,
            height: size.height,
            mipmapped: false
        )
        descriptor.usage = .shaderWrite
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
            throw .surfaceCreation
        }
        if counted { FlowMetrics.increment(.surfaceAlloc) }
        return texture
    }

    static func make(
        device: any MTLDevice,
        size: PixelSize,
        pixelFormat: DisplayPixelFormat
    ) throws(MetalError) -> (surface: IOSurfaceRef, texture: any MTLTexture) {
        let surface = try makeSurface(size: size, pixelFormat: pixelFormat)
        return try (surface, makeTexture(device: device, surface: surface, size: size, pixelFormat: pixelFormat))
    }

    /// Residency for render targets a presenter owns, as `CAMetalLayer.residencySet` is for drawables.
    static func makeResidencySet(device: any MTLDevice, label: String) throws(MetalError) -> any MTLResidencySet {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = label
        do {
            return try device.makeResidencySet(descriptor: descriptor)
        } catch {
            throw .surfaceCreation
        }
    }
}
