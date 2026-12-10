@testable import FlowMetal
@testable import FlowModuleConformance
import CoreVideo
import Metal
import Testing

extension Trait where Self == ConditionTrait {
    /// Skips where there is no Metal 4 GPU, as on a virtual machine's paravirtual GPU.
    static var requiresMetal4: Self {
        .enabled(if: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true, "Requires a Metal 4 GPU")
    }
}

extension NodePassRunner {
    /// The planes of a 4 × 4 NV12 frame, as `Metal4NodeBindings` take decoded planes.
    func decodedPlanes() throws -> SourceTextures {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &created)
        guard let buffer = created, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
              let planes = SourceTextures.make(surface, of: buffer, device: device, descriptor: SourceTextures.makeDescriptor())
        else { throw RunnerError.texture }
        return planes
    }
}
