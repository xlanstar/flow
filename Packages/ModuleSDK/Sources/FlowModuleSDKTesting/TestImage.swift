public import FlowModuleSDK
import Metal

/// An RGBA picture of normalized values for `TestDisplayNode.render`, row by row from the top left. Pictures of the same
/// pixels are equal, whatever their `storage`.
public struct TestImage: Sendable, Hashable {
    /// How the texture a node reads holds the picture.
    public enum Storage: Sendable, Hashable {
        /// Floats, as what a node wrote; of `TextureFormat.r16Float`, only the first channel.
        case float(TextureFormat)
        /// Integers of 1 to 16 bits, as a decoded plane: in 8-bit samples, or in the low bits of 16-bit ones, which the
        /// pass's multiplier scales to the normalized values. Only for a node's input at a plane hook, and for `LUMA`,
        /// `CHROMA`, and `CHROMA_SCALED`.
        case decoded(bitDepth: Int)
    }

    public var width: Int
    public var height: Int
    public var pixels: [SIMD4<Float>]
    /// `nil` for floats of 16 bits with the channels of the plane the picture is, four for any other. `render` returns
    /// what the node wrote as Flow holds it, so the nodes after it read, and bind, a texture of its format.
    public var storage: Storage?

    public init(width: Int, height: Int, fill: SIMD4<Float> = .zero, storage: Storage? = nil) {
        self.init(width: width, height: height, pixels: Array(repeating: fill, count: width * height), storage: storage)
    }

    public init(width: Int, height: Int, pixels: [SIMD4<Float>], storage: Storage? = nil) {
        precondition(pixels.count == width * height, "pixels must hold width × height values")
        if case .decoded(let bitDepth) = storage { precondition((1...16).contains(bitDepth), "bitDepth must be 1 to 16") }
        self.width = width
        self.height = height
        self.pixels = pixels
        self.storage = storage
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size && lhs.pixels == rhs.pixels
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(size)
        hasher.combine(pixels)
    }

    public var size: PixelSize { PixelSize(width: width, height: height) }

    /// What `configure` gets for it as a picture of `format`, unless `storage` is of another; as in Flow, a decoded
    /// plane's is `format` too.
    func spec(_ format: TextureFormat) -> NodeSpec {
        if case .float(let format) = storage { NodeSpec(size: size, pixelFormat: format) } else { NodeSpec(size: size, pixelFormat: format) }
    }

    /// A shared texture of its first channels, as many as `spec(format)` has, held as `storage`.
    func texture(on device: any MTLDevice, format: TextureFormat) throws(ModuleError) -> Metal4NodeTexture {
        if case .decoded(let bitDepth) = storage { return try decodedTexture(on: device, channels: format.channelCount, bitDepth: bitDepth) }
        let spec = spec(format)
        let texture = try makeTexture(spec, on: device)
        switch spec.pixelFormat {
        case .r16Float: Self.write(pixels.map { Float16($0.x) }, to: texture)
        case .rg16Float: Self.write(pixels.map { SIMD2(Float16($0.x), Float16($0.y)) }, to: texture)
        case .rgba16Float: Self.write(pixels.map { SIMD4<Float16>($0) }, to: texture)
        case .r32Float: Self.write(pixels.map(\.x), to: texture)
        case .rg32Float: Self.write(pixels.map(\.lowHalf), to: texture)
        case .rgba32Float: Self.write(pixels, to: texture)
        }
        return Metal4NodeTexture(texture: texture)
    }

    private func decodedTexture(on device: any MTLDevice, channels: Int, bitDepth: Int) throws(ModuleError) -> Metal4NodeTexture {
        guard channels <= 2 else { throw ModuleError(.failed, "only a plane is decoded, not a picture of \(channels) channels") }
        let format: MTLPixelFormat = if bitDepth <= 8 { channels == 1 ? .r8Unorm : .rg8Unorm } else { channels == 1 ? .r16Unorm : .rg16Unorm }
        let texture = try makeTexture(format, size: size, on: device)
        let maximum = Float((1 << bitDepth) - 1)
        let samples = pixels.map { pixel in
            let sample = (pixel.lowHalf.clamped(lowerBound: .zero, upperBound: .one) * maximum).rounded(.toNearestOrEven)
            return SIMD2(UInt16(sample.x), UInt16(sample.y))
        }
        switch format {
        case .r8Unorm: Self.write(samples.map { UInt8($0.x) }, to: texture)
        case .rg8Unorm: Self.write(samples.map { SIMD2<UInt8>(truncatingIfNeeded: $0) }, to: texture)
        case .r16Unorm: Self.write(samples.map(\.x), to: texture)
        default: Self.write(samples, to: texture)
        }
        return Metal4NodeTexture(texture: texture, multiplier: (bitDepth <= 8 ? 255 : 65_535) / maximum)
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
        self.init(width: texture.width, height: texture.height, pixels: pixels, storage: .float(format))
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
    try makeTexture(spec.pixelFormat.metal, size: spec.size, on: device, storage: storage)
}

private func makeTexture(
    _ format: MTLPixelFormat, size: PixelSize, on device: any MTLDevice, storage: MTLStorageMode = .shared
) throws(ModuleError) -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: format, width: size.width, height: size.height, mipmapped: false
    )
    descriptor.usage = [.shaderRead, .shaderWrite]
    descriptor.storageMode = storage
    guard let texture = device.makeTexture(descriptor: descriptor) else { throw ModuleError(.failed, "cannot make a texture") }
    return texture
}
