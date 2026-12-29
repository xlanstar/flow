import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Metal

/// `DisplayStep.YUVMatrix`, each with a specialized pipeline (`FLOW_FC_MATRIX`).
enum KernelMatrix: CaseIterable, Sendable, CustomStringConvertible {
    case bt601
    case bt709
    case bt2020
    case identity

    init(_ matrix: DisplayStep.YUVMatrix) {
        self = switch matrix {
        case .smpte170m: .bt601
        case .bt709: .bt709
        case .bt2020NCL: .bt2020
        case .identity: .identity
        }
    }

    /// `FLOW_MATRIX_*`.
    var constant: Int32 {
        switch self {
        case .bt601: FLOW_MATRIX_BT601
        case .bt709: FLOW_MATRIX_BT709
        case .bt2020: FLOW_MATRIX_BT2020_NCL
        case .identity: FLOW_MATRIX_IDENTITY
        }
    }

    var description: String {
        switch self {
        case .bt601: "BT.601"
        case .bt709: "BT.709"
        case .bt2020: "BT.2020"
        case .identity: "identity"
        }
    }
}

/// How the display pass samples the source planes (`FLOW_FC_PLANES`).
enum KernelPlanes: Sendable {
    case biPlanar
    case luma
    case triPlanar

    init(_ layout: VideoPixelFormat.PlaneLayout) {
        self = switch layout {
        case .biPlanar: .biPlanar
        case .luma: .luma
        case .triPlanar: .triPlanar
        }
    }

    /// `FLOW_PLANES_*`.
    var constant: Int32 {
        switch self {
        case .biPlanar: FLOW_PLANES_BIPLANAR
        case .luma: FLOW_PLANES_LUMA
        case .triPlanar: FLOW_PLANES_TRIPLANAR
        }
    }
}

/// Transfer function a step of the display pass works in, or `.none` without the step: `FLOW_FC_ADJUST` (the light
/// adjustments act in), `FLOW_FC_OVERLAY` (how overlays are encoded), the light steps, and `FLOW_FC_ENCODE` (how
/// tone-mapped light is encoded).
enum KernelTransfer: Sendable {
    case none
    /// The signal as it is (adjustments of SDR sources), or sRGB (overlays, encoding).
    case sdr
    case pq
    case hlg
    /// Extended-range linear light, 1 = SDR white (overlays, encoding).
    case linear

    /// PQ, HLG, or linear for those; `.sdr` for the rest.
    init(_ transfer: TransferCharacteristics) {
        self = switch transfer {
        case .smpte2084: .pq
        case .aribStdB67: .hlg
        case .linear: .linear
        default: .sdr
        }
    }

    init(_ curve: DisplayStep.EncodingCurve) {
        self = switch curve {
        case .srgb: .sdr
        case .linear: .linear
        }
    }

    init(_ curve: DisplayStep.OverlayCurve) {
        self = switch curve {
        case .srgb: .sdr
        case .smpte2084: .pq
        case .aribStdB67: .hlg
        case .linear: .linear
        }
    }

    /// `FLOW_TRANSFER_*`.
    var constant: Int32 {
        switch self {
        case .none: FLOW_TRANSFER_NONE
        case .sdr: FLOW_TRANSFER_SDR
        case .pq: FLOW_TRANSFER_PQ
        case .hlg: FLOW_TRANSFER_HLG
        case .linear: FLOW_TRANSFER_LINEAR
        }
    }
}

/// What the display pass reads at `FLOW_TEXTURE_PLANE0` (`FLOW_FC_INPUT`).
enum KernelInput: Sendable {
    /// Every plane of the source, or textures in their place (`KernelVariant.planeTextures`).
    case planes
    /// One earlier pass's non-linear R'G'B'.
    case rgb
    /// `NATIVE`: Y'CbCr at luma size.
    case native

    /// `FLOW_INPUT_*`.
    var constant: Int32 {
        switch self {
        case .planes: FLOW_INPUT_PLANES
        case .rgb: FLOW_INPUT_RGB
        case .native: FLOW_INPUT_NATIVE
        }
    }
}

/// What a pass that merges planes writes (`FLOW_FC_MERGE`, `PlaneMerge.Output`).
enum KernelMerge: Sendable {
    /// R'G'B': the pass converts.
    case none
    case native
    case chroma

    init(_ output: PlaneMerge.Output) {
        self = switch output {
        case .native: .native
        case .chroma: .chroma
        }
    }

    /// `FLOW_MERGE_*`.
    var constant: Int32 {
        switch self {
        case .none: FLOW_MERGE_NONE
        case .native: FLOW_MERGE_NATIVE
        case .chroma: FLOW_MERGE_CHROMA
        }
    }
}

/// Planes a node wrote in place of the decoded ones (`FLOW_FC_PLANE_TEXTURES`).
struct KernelPlaneTextures: OptionSet, Hashable, Sendable {
    let rawValue: Int32

    static let luma = Self(rawValue: FLOW_PLANE_TEXTURE_LUMA)
    /// Cb and Cr in one texture.
    static let chroma = Self(rawValue: FLOW_PLANE_TEXTURE_CHROMA)
}

/// A function constant of `flow_display`: its index (`FLOW_FC_*`) and value.
enum FunctionConstant: Equatable {
    case bool(Int32, Bool)
    case int(Int32, Int32)

    func set(in values: MTLFunctionConstantValues) {
        switch self {
        case .bool(let index, var value):
            values.setConstantValue(&value, type: .bool, index: Int(index))
        case .int(let index, var value):
            values.setConstantValue(&value, type: .int, index: Int(index))
        }
    }
}

/// One specialization of the display pass: the steps of a `FusedPass` as function constants. The kernel writes any
/// target format, so the format is not part of it.
struct KernelVariant: Hashable, Sendable, CustomStringConvertible {
    var input = KernelInput.planes
    var planes = KernelPlanes.biPlanar
    var matrix: KernelMatrix
    var fullRange: Bool
    var bitDepth: Int
    var adjust = KernelTransfer.none
    var overlay = KernelTransfer.none
    /// With `overlay`: the target is fixed-point (`FLOW_FC_CLAMPS_UNDER_OVERLAY`).
    var clampsUnderOverlay = false
    var writesOutput = false
    /// Around a scale node (docs/architecture/rendering.md#built-in-steps).
    var linearize = KernelTransfer.none
    var sigmoidize = false
    var unsigmoidize = false
    var delinearize = KernelTransfer.none
    /// The graph's tone mapping, and the encoding after it (docs/architecture/rendering.md#built-in-steps).
    var toneMap = false
    var encode = KernelTransfer.none
    /// Bits per channel of the ordered dither; 0 for none.
    var dither = 0
    /// The sampler node the pass fetches with (`Metal4SamplerNode.functionKey`); `nil` for none.
    var sampler: String?
    var planeTextures: KernelPlaneTextures = []
    var merge = KernelMerge.none

    /// Every bi-planar Minimal combination (docs/architecture/rendering.md#displayruntime); luma only (monochrome), three
    /// planes (software decoders), R'G'B' (the identity matrix), tone-mapped images, color adjustments, and overlays
    /// compile when a plan first needs them, off the main actor (`Metal4DisplayRuntime.preparePipeline`).
    static let prewarmed: [KernelVariant] = {
        var keys: [KernelVariant] = []
        for bitDepth in [8, 10] {
            for matrix in [KernelMatrix.bt601, .bt709, .bt2020] {
                for fullRange in [false, true] {
                    keys.append(KernelVariant(matrix: matrix, fullRange: fullRange, bitDepth: bitDepth))
                }
            }
        }
        return keys
    }()

    /// Every function constant of `flow_display` (`FLOW_FC_*`), each set from this variant.
    var functionConstants: [FunctionConstant] {
        [
            .int(FLOW_FC_INPUT, input.constant),
            .int(FLOW_FC_PLANES, planes.constant),
            .int(FLOW_FC_MATRIX, matrix.constant),
            .bool(FLOW_FC_FULL_RANGE, fullRange),
            .int(FLOW_FC_BIT_DEPTH, Int32(bitDepth)),
            .int(FLOW_FC_ADJUST, adjust.constant),
            .int(FLOW_FC_OVERLAY, overlay.constant),
            .bool(FLOW_FC_WRITES_OUTPUT, writesOutput),
            .int(FLOW_FC_LINEARIZE, linearize.constant),
            .bool(FLOW_FC_SIGMOIDIZE, sigmoidize),
            .bool(FLOW_FC_UNSIGMOIDIZE, unsigmoidize),
            .int(FLOW_FC_DELINEARIZE, delinearize.constant),
            .bool(FLOW_FC_TONE_MAP, toneMap),
            .int(FLOW_FC_ENCODE, encode.constant),
            .int(FLOW_FC_DITHER, Int32(dither)),
            .bool(FLOW_FC_SAMPLER, sampler != nil),
            .bool(FLOW_FC_CLAMPS_UNDER_OVERLAY, clampsUnderOverlay),
            .int(FLOW_FC_PLANE_TEXTURES, planeTextures.rawValue),
            .int(FLOW_FC_MERGE, merge.constant),
        ]
    }

    /// For a pass that reads an earlier pass's R'G'B': the source's fields do not apply, so one variant serves all.
    static func rgb(writesOutput: Bool) -> Self {
        KernelVariant(input: .rgb, matrix: .bt709, fullRange: false, bitDepth: 8, writesOutput: writesOutput)
    }

    /// The light steps, tone mapping, encoding, and dither of `program`.
    func light(of program: DisplayProgram) -> Self {
        var variant = self
        variant.linearize = program.linearize
        variant.sigmoidize = program.sigmoidize
        variant.unsigmoidize = program.unsigmoidize
        variant.delinearize = program.delinearize
        variant.toneMap = program.toneMap
        variant.encode = program.encode
        variant.dither = program.dither
        return variant
    }

    var description: String {
        let source = switch merge {
        case .none: "\(matrix) \(fullRange ? "full" : "limited") \(bitDepth)-bit"
        case .native: "\(bitDepth)-bit planes to NATIVE"
        case .chroma: "\(bitDepth)-bit chroma"
        }
        return (input == .rgb ? "R'G'B'" : source) + (input == .native ? " from NATIVE" : "")
            + (planeTextures.contains(.luma) ? " with a luma texture" : "") + (planeTextures.contains(.chroma) ? " with a chroma texture" : "")
            + (adjust == .none ? "" : " adjusted in \(adjust)") + (overlay == .none ? "" : " with \(overlay) overlay")
            + (clampsUnderOverlay ? " over the clamped picture" : "")
            + (linearize == .none ? "" : " linearized from \(linearize)") + (sigmoidize ? " sigmoidized" : "")
            + (unsigmoidize ? " unsigmoidized" : "") + (delinearize == .none ? "" : " to \(delinearize)")
            + (toneMap ? " tone mapped" : "") + (encode == .none ? "" : " encoded as \(encode)")
            + (dither == 0 ? "" : " dithered to \(dither)-bit") + (writesOutput ? " writing OUTPUT" : "")
            + (sampler.map { " sampled by \($0)" } ?? "")
    }
}
