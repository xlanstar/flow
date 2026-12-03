import Metal

/// The constant `//!TEXTURE`s of one shader on one device, filled from the file once and shared by its passes, each
/// with its `//!FILTER` and `//!BORDER` (docs/architecture/modules.md#usershaders).
// @unchecked Sendable: immutable; Metal objects that only the GPU reads after `init`.
final class UserShaderTextures: @unchecked Sendable {
    struct Entry {
        let texture: any MTLTexture
        let sampler: any MTLSamplerState
    }

    /// By `//!TEXTURE` name.
    let entries: [String: Entry]
    /// Their memory, for each frame that runs a pass binding them; `nil` without textures.
    let residencySet: (any MTLResidencySet)?

    /// Leaves out `//!STORAGE` textures, which passes would write.
    init(_ shader: UserShader, device: any MTLDevice) throws(UserShaderBuildError) {
        var entries: [String: Entry] = [:]
        for texture in shader.textures where !texture.isStorage {
            guard let made = Self.texture(texture, device: device), let sampler = Self.sampler(texture, device: device) else {
                throw .unsupported("//!TEXTURE \(texture.name) of \(texture.size.map(String.init).joined(separator: "×"))")
            }
            entries[texture.name] = Entry(texture: made, sampler: sampler)
        }
        self.entries = entries
        guard !entries.isEmpty else {
            residencySet = nil
            return
        }
        guard let set = try? device.makeResidencySet(descriptor: MTLResidencySetDescriptor()) else { throw .noDevice }
        for entry in entries.values {
            set.addAllocation(entry.texture)
        }
        set.commit()
        residencySet = set
    }

    private static func texture(_ texture: UserShaderTexture, device: any MTLDevice) -> (any MTLTexture)? {
        let format = texture.format
        // Metal has no 3-component formats: alpha is filled with one.
        let components = format.components == 3 ? 4 : format.components
        guard let pixelFormat = pixelFormat(format, components: components) else { return nil }
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = switch texture.size.count {
        case 1: .type1D
        case 2: .type2D
        default: .type3D
        }
        descriptor.pixelFormat = pixelFormat
        descriptor.width = texture.size[0]
        descriptor.height = texture.size.count > 1 ? texture.size[1] : 1
        descriptor.depth = texture.size.count > 2 ? texture.size[2] : 1
        descriptor.usage = .shaderRead
        // Filled once from the CPU and small: not worth a blit to private memory.
        descriptor.storageMode = .shared
        guard let made = device.makeTexture(descriptor: descriptor) else { return nil }
        let data = texels(texture.data, format: format, components: components)
        let bytesPerRow = descriptor.width * components * format.bitsPerComponent / 8
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            made.replace(
                region: MTLRegionMake3D(0, 0, 0, descriptor.width, descriptor.height, descriptor.depth),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: descriptor.textureType == .type3D ? bytesPerRow * descriptor.height : 0
            )
        }
        return made
    }

    /// The file's texels as the texture stores them: `16f` as half floats, 3 components padded with one.
    private static func texels(_ data: [UInt8], format: UserShaderTextureFormat, components: Int) -> [UInt8] {
        var data = data
        if format.dataBitsPerComponent != format.bitsPerComponent {
            data = stride(from: 0, to: data.count, by: 4).flatMap { index -> [UInt8] in
                let bits = UInt32(data[index]) | UInt32(data[index + 1]) << 8 | UInt32(data[index + 2]) << 16 | UInt32(data[index + 3]) << 24
                let half = Float16(Float(bitPattern: bits)).bitPattern
                return [UInt8(truncatingIfNeeded: half), UInt8(truncatingIfNeeded: half >> 8)]
            }
        }
        guard components != format.components else { return data }
        let bytes = format.bitsPerComponent / 8
        let one: [UInt8] = switch (format.kind, bytes) {
        case (.unorm, _): Array(repeating: 0xFF, count: bytes)
        case (.snorm, 1): [0x7F]
        case (.snorm, _): [0xFF, 0x7F]
        case (.float, 2): [0x00, 0x3C]
        case (.float, _): [0x00, 0x00, 0x80, 0x3F]
        case (.uint, _), (.sint, _): [1] + Array(repeating: 0, count: bytes - 1)
        }
        let texel = 3 * bytes
        return stride(from: 0, to: data.count, by: texel).flatMap { Array(data[$0..<($0 + texel)]) + one }
    }

    private static func pixelFormat(_ format: UserShaderTextureFormat, components: Int) -> MTLPixelFormat? {
        let formats: [MTLPixelFormat]
        switch (format.kind, format.bitsPerComponent) {
        case (.unorm, 8): formats = [.r8Unorm, .rg8Unorm, .rgba8Unorm]
        case (.unorm, 16): formats = [.r16Unorm, .rg16Unorm, .rgba16Unorm]
        case (.snorm, 8): formats = [.r8Snorm, .rg8Snorm, .rgba8Snorm]
        case (.snorm, 16): formats = [.r16Snorm, .rg16Snorm, .rgba16Snorm]
        case (.uint, 8): formats = [.r8Uint, .rg8Uint, .rgba8Uint]
        case (.uint, 16): formats = [.r16Uint, .rg16Uint, .rgba16Uint]
        case (.uint, 32): formats = [.r32Uint, .rg32Uint, .rgba32Uint]
        case (.sint, 8): formats = [.r8Sint, .rg8Sint, .rgba8Sint]
        case (.sint, 16): formats = [.r16Sint, .rg16Sint, .rgba16Sint]
        case (.sint, 32): formats = [.r32Sint, .rg32Sint, .rgba32Sint]
        case (.float, 16): formats = [.r16Float, .rg16Float, .rgba16Float]
        case (.float, 32): formats = [.r32Float, .rg32Float, .rgba32Float]
        default: return nil
        }
        return formats[components == 4 ? 2 : components - 1]
    }

    private static func sampler(_ texture: UserShaderTexture, device: any MTLDevice) -> (any MTLSamplerState)? {
        let descriptor = MTLSamplerDescriptor()
        let filter: MTLSamplerMinMagFilter = texture.filter == .linear ? .linear : .nearest
        descriptor.minFilter = filter
        descriptor.magFilter = filter
        let address: MTLSamplerAddressMode = switch texture.border {
        case .clamp: .clampToEdge
        case .repeat: .repeat
        case .mirror: .mirrorRepeat
        }
        descriptor.sAddressMode = address
        descriptor.tAddressMode = address
        descriptor.rAddressMode = address
        descriptor.supportArgumentBuffers = true
        return device.makeSamplerState(descriptor: descriptor)
    }
}
