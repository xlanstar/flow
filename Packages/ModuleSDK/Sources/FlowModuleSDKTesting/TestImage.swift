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

    func spec(_ format: TextureFormat) -> NodeSpec { NodeSpec(size: size, pixelFormat: format) }

    /// A shared texture of its first channels, as many as `format` has.
    func texture(on device: any MTLDevice, format: TextureFormat) throws(ModuleError) -> any MTLTexture {
        let texture = try makeTexture(spec(format), on: device)
        switch format {
        case .r16Float: Self.write(pixels.map { Float16($0.x) }, to: texture)
        case .rg16Float: Self.write(pixels.map { SIMD2(Float16($0.x), Float16($0.y)) }, to: texture)
        case .rgba16Float: Self.write(pixels.map { SIMD4<Float16>($0) }, to: texture)
        case .r32Float: Self.write(pixels.map(\.x), to: texture)
        case .rg32Float: Self.write(pixels.map(\.lowHalf), to: texture)
        case .rgba32Float: Self.write(pixels, to: texture)
        }
        return texture
    }

    /// What `texture`, shared and of `format`, holds, as a shader reads it: 0 for a channel the format lacks, 1 for alpha.
    init(_ texture: any MTLTexture, format: TextureFormat) {
        let pixels: [SIMD4<Float>] = switch format {
        case .r16Float: Self.read(texture, as: Float16.self).map { SIMD4(Float($0), 0, 0, 1) }
        case .rg16Float: Self.read(texture, as: SIMD2<Float16>.self).map { SIMD4(Float($0.x), Float($0.y), 0, 1) }
        case .rgba16Float: Self.read(texture, as: SIMD4<Float16>.self).map { SIMD4<Float>($0) }
        case .r32Float: Self.read(texture, as: Float.self).map { SIMD4($0, 0, 0, 1) }
        case .rg32Float: Self.read(texture, as: SIMD2<Float>.self).map { SIMD4($0.x, $0.y, 0, 1) }
        case .rgba32Float: Self.read(texture, as: SIMD4<Float>.self)
        }
        self.init(width: texture.width, height: texture.height, pixels: pixels)
    }

    private static func write<Pixel: BitwiseCopyable>(_ pixels: [Pixel], to texture: any MTLTexture) {
        texture.replace(
            region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
            withBytes: pixels, bytesPerRow: texture.width * MemoryLayout<Pixel>.stride
        )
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
}

/// A texture of `spec` the GPU reads and writes.
func makeTexture(_ spec: NodeSpec, on device: any MTLDevice, storage: MTLStorageMode = .shared) throws(ModuleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: spec.pixelFormat.metal, width: spec.size.width, height: spec.size.height, mipmapped: false
    )
    descriptor.usage = [.shaderRead, .shaderWrite]
    descriptor.storageMode = storage
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw ModuleError(.failed, "cannot make a texture") }
    return texture
}
