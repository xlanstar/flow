import Darwin
public import FlowMetal
public import FlowModuleAPI
public import Metal

/// A convolution filter of `ScalerNode` (docs/architecture/modules.md#effects).
public enum ScalerFilter: String, Sendable, Hashable, CaseIterable {
    /// Lanczos, 3 lobes, separable.
    case lanczos
    /// Jinc-windowed jinc, 3 lobes, radial (EWA): no separable filter's blocky diagonals.
    case ewaLanczos = "ewa-lanczos"
    case spline36
    /// Cubic, b = 0, c = 0.5: sharp.
    case catmullRom = "catmull-rom"
    /// Cubic, b = c = 1/3: soft, little ringing.
    case mitchell

    /// Half the taps per axis at 1:1 or upscaling, in input texels.
    var radius: Float {
        switch self {
        case .lanczos, .spline36: 3
        case .ewaLanczos: Float(Self.jincZero3)
        case .catmullRom, .mitchell: 2
        }
    }

    /// `EFFECTS_FC_FILTER`.
    var filterKind: Int32 {
        switch self {
        case .catmullRom, .mitchell: 0
        case .lanczos: 1
        case .spline36: 2
        case .ewaLanczos: 3
        }
    }

    /// b, c of a cubic.
    var cubic: SIMD2<Float> {
        switch self {
        case .catmullRom: SIMD2(0, 0.5)
        case .mitchell: SIMD2(1.0 / 3, 1.0 / 3)
        default: .zero
        }
    }

    /// Third and first zeros of jinc(x) = 2 J₁(πx) / (πx): the EWA filter's radius, and where its window reaches zero.
    static let jincZero3 = 3.2383154841662362
    static let jincZero1 = 1.2196698912665045

    static func jinc(_ x: Double) -> Double {
        x < 1e-8 ? 1 : 2 * j1(Double.pi * x) / (Double.pi * x)
    }

    /// Weight of the radial filter at `distance`.
    static func ewaWeight(_ distance: Double) -> Double {
        distance >= jincZero3 ? 0 : jinc(distance) * jinc(distance * jincZero1 / jincZero3)
    }
}

/// A `scale` sampler: resamples its input to `NodeContext.scaledSize` with `filter`, in whatever light its hook has
/// (docs/architecture/rendering.md#hook-points).
// @unchecked Sendable: immutable; the GPU only reads the weights.
public final class ScalerNode: Metal4SamplerNode, @unchecked Sendable {
    public let descriptor: NodeDescriptor
    public let filter: ScalerFilter
    public let residencySet: (any MTLResidencySet)?
    private let shaders: EffectsShaders
    /// What `encode` writes each frame.
    private let uniforms: ScaleUniforms
    /// EWA: the table `uniforms` points to.
    private let weights: (any MTLBuffer)?

    /// Entries of the radial filter's weight table, over the distance squared.
    static let tableEntries = 1024
    /// `EFFECTS_FC_FILTER`.
    static let filterConstant = 0

    init(_ filter: ScalerFilter, shaders: EffectsShaders) throws(EffectsError) {
        self.filter = filter
        self.shaders = shaders
        descriptor = NodeDescriptor(id: filter.rawValue, placement: .display(.scale), isSampler: true)
        (weights, residencySet) = filter == .ewaLanczos ? try Self.makeWeights(filter, device: shaders.device) : (nil, nil)
        let radius = filter.radius
        uniforms = ScaleUniforms(
            filter: SIMD4(radius, filter.cubic.x, filter.cubic.y, 0),
            table: SIMD4(radius * radius, Float(Self.tableEntries), 0, 0),
            weights: weights?.gpuAddress ?? 0
        )
    }

    /// On the system default device.
    public convenience init(_ filter: ScalerFilter) throws(EffectsError) {
        try self.init(filter, shaders: EffectsShaders())
    }

    public func configure(input: NodeSpec, context: NodeContext) -> NodeTextures {
        NodeTextures(output: NodeSpec(texture: TextureSpec(size: context.scaledSize, pixelFormat: input.texture.pixelFormat)))
    }

    public func setQuality(_ level: Int) {}

    public func prepare(device: any MTLDevice) throws -> MTL4FunctionDescriptor {
        let constants = MTLFunctionConstantValues()
        var kind = filter.filterKind
        constants.setConstantValue(&kind, type: .int, index: Self.filterConstant)
        return try shaders.function("effects_scale", constants: constants, on: device)
    }

    public func encode(uniforms pointer: UnsafeMutableRawPointer, headroom: Double, state: (any NodeState)?) {
        pointer.storeBytes(of: uniforms, as: ScaleUniforms.self)
    }

    /// The radial filter's weights over the distance squared, `tableEntries` + 1 so interpolation never reads past.
    private static func makeWeights(_ filter: ScalerFilter, device: any MTLDevice) throws(EffectsError)
        -> ((any MTLBuffer)?, (any MTLResidencySet)?) {
        let radius2 = Double(filter.radius * filter.radius)
        let weights = (0...tableEntries).map { index in
            Float(ScalerFilter.ewaWeight((Double(index) / Double(tableEntries) * radius2).squareRoot()))
        }
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = "Flow \(filter.rawValue)"
        guard let buffer = device.makeBuffer(bytes: weights, length: weights.count * MemoryLayout<Float>.stride, options: .storageModeShared),
              let residency = try? device.makeResidencySet(descriptor: descriptor)
        else { throw .resourceCreation("\(filter.rawValue) weights") }
        residency.addAllocation(buffer)
        residency.commit()
        return (buffer, residency)
    }
}

/// Mirrors `effects::ScaleUniforms`.
struct ScaleUniforms {
    var filter: SIMD4<Float>
    var table: SIMD4<Float>
    /// GPU address of the EWA weights; 0 for the rest.
    var weights: UInt64
}
