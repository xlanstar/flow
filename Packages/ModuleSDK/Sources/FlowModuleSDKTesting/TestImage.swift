public import FlowModuleSDK
import Metal

/// An RGBA picture of normalized values for `TestDisplayNode.render`, row by row from the top left.
public struct TestImage: Sendable, Hashable {
    public var width: Int
    public var height: Int
    public var pixels: [SIMD4<Float>]

    public init(width: Int, height: Int, fill: SIMD4<Float> = .zero) {
        self.init(width: width, height: height, pixels: Array(repeating: fill, count: width * height))
    }

    public init(width: Int, height: Int, pixels: [SIMD4<Float>]) {
        precondition(pixels.count == width * height, "pixels must hold width × height values")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public var size: PixelSize { PixelSize(width: width, height: height) }

    /// As the input of a node: `rgba16Float`.
    var spec: NodeSpec { NodeSpec(size: size, pixelFormat: .rgba16Float) }

    /// A shared `rgba16Float` texture of it.
    func texture(on device: any MTLDevice) throws(ModuleError) -> any MTLTexture {
        let texture = try makeTexture(spec, on: device)
        let values = pixels.map { SIMD4<Float16>($0) }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values, bytesPerRow: width * 8)
        return texture
    }

    /// What `texture`, shared and of `format`, holds.
    init(_ texture: any MTLTexture, format: DisplayPixelFormat) {
        let pixels: [SIMD4<Float>] = switch format {
        case .rgba16Float: Self.read(texture, as: SIMD4<Float16>.self).map { SIMD4<Float>($0) }
        case .bgra8Unorm: Self.read(texture, as: SIMD4<UInt8>.self).map { SIMD4<Float>(Float($0.z), Float($0.y), Float($0.x), Float($0.w)) / 255 }
        case .rgb10a2Unorm: Self.read(texture, as: UInt32.self).map(Self.unpack1010102)
        case .bgr10a2Unorm: Self.read(texture, as: UInt32.self).map { Self.unpack1010102($0)[SIMD4(2, 1, 0, 3)] }
        }
        self.init(width: texture.width, height: texture.height, pixels: pixels)
    }

    private static func read<Pixel>(_ texture: any MTLTexture, as _: Pixel.Type) -> [Pixel] {
        let count = texture.width * texture.height
        return [Pixel](unsafeUninitializedCapacity: count) { buffer, initialized in
            guard let address = buffer.baseAddress else { return }
            texture.getBytes(
                address, bytesPerRow: texture.width * MemoryLayout<Pixel>.stride,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0
            )
            initialized = count
        }
    }

    /// Four channels of 10, 10, 10, and 2 bits, the first in the low bits.
    private static func unpack1010102(_ value: UInt32) -> SIMD4<Float> {
        SIMD4(Float(value & 0x3FF) / 1023, Float(value >> 10 & 0x3FF) / 1023, Float(value >> 20 & 0x3FF) / 1023, Float(value >> 30) / 3)
    }
}

/// A shared texture of `spec` the GPU reads and writes.
func makeTexture(_ spec: NodeSpec, on device: any MTLDevice) throws(ModuleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: spec.pixelFormat.metal, width: spec.size.width, height: spec.size.height, mipmapped: false
    )
    descriptor.usage = [.shaderRead, .shaderWrite]
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw ModuleError(.failed, "cannot make a texture") }
    return texture
}
