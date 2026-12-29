@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Testing

/// The plan invariants (docs/architecture/rendering.md#plan-invariants) hold for what `DisplayGraph` compiles; runtimes do
/// not check them.
struct PlanInvariantTests {
    static let source = PixelSize(width: 1920, height: 1080)

    static let colors: [ColorInfo] = [
        ColorInfo(range: .limited),
        ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft),
        ColorInfo(primaries: .bt2020, transfer: .aribStdB67, matrix: .bt2020NCL, range: .full),
        // Approximated: DCI-P3 primaries, a gamma 2.2 curve, the FCC matrix.
        ColorInfo(primaries: .smpte431, transfer: .gamma22, matrix: .fcc, range: .limited, chromaLocation: .center),
    ]

    /// Modules' nodes at every kind of hook, and the choices that bind them.
    static let nodeSets: [(nodes: [StubNode], toneMapper: ToneMapChoice, dither: DitherChoice)] = [
        ([], .auto, .auto),
        ([StubNode("invert", at: .main)], .auto, .auto),
        ([StubNode.scaler()], .bt2390, .auto),
        ([StubNode.sampler()], .auto, .ordered),
        ([StubNode("sharpen", at: .scaled, isSampler: true), StubNode.sampler()], .auto, .auto),
        ([StubNode("hable", at: .tonemap)], .node("hable"), .auto),
        ([StubNode("grade", at: .output), StubNode("blue", at: .dither)], .auto, .node("blue")),
        (
            [
                StubNode.resizing("doubler", at: .plane(.luma), factor: 2),
                StubNode("krig", at: .plane(.chroma), bindings: [.luma]),
                StubNode("deband", at: .native),
            ],
            .auto, .auto
        ),
        ([StubNode("chroma", at: .planeScaled(.chroma)), StubNode.scaler()], .auto, .auto),
        (
            [
                StubNode("edges", at: .main, savedTexture: DisplayTextureName("EDGES")),
                StubNode("conv", at: .main, readsInput: false, bindings: [DisplayTextureName("EDGES")]),
                StubNode("binder", at: .scaled, bindings: [.main, DisplayTextureName("EDGES"), .chroma]),
                StubNode("unbound", at: .output, savedTexture: DisplayTextureName("UNUSED")),
            ],
            .auto, .no
        ),
    ]

    @Test func compiledPlansMeetTheInvariants() throws {
        var compiled = 0
        for format in [VideoPixelFormat.nv12, .p010, .p210, .nv24, .p410, .gray10, .yuv420p, .yuv444p10] {
            for color in Self.colors {
                for (nodes, toneMapper, dither) in Self.nodeSets {
                    for options in Self.options(toneMapper: toneMapper, dither: dither) {
                        for target in Self.targets {
                            for overlay in [false, true] {
                                let input = DisplayGraphInput(
                                    source: StreamSpec(
                                        size: Self.source,
                                        pixelFormat: format,
                                        color: color,
                                        hdr: HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400),
                                        geometry: .identity
                                    ),
                                    options: options,
                                    outputSize: target.size,
                                    headroom: target.headroom,
                                    capability: target.capability,
                                    overlay: overlay
                                )
                                let result = try DisplayGraph.compile(input, nodes: DisplayNodes(runtime: StubNode.runtime, nodes: nodes))
                                let violations = PlanInvariants.violations(of: result.plan, nodes: result.nodes)
                                #expect(violations.isEmpty, "\(violations) for \(input)")
                                compiled += 1
                            }
                        }
                    }
                }
            }
        }
        #expect(compiled > 1000)
    }

    /// Scaling light, adjustment, and rotation, each with `toneMapper` and `dither`.
    static func options(toneMapper: ToneMapChoice, dither: DitherChoice) -> [RenderOptions] {
        let adjusted = UserColorAdjustment(brightness: 10, contrast: -20, saturation: 30, gamma: 50)
        return [ScaleLight.auto, .linear, .sigmoid, .gamma].flatMap { light in
            [UserColorAdjustment.neutral, adjusted].map { adjustment in
                RenderOptions(
                    rotation: adjustment == .neutral ? .none : .clockwise90,
                    adjustment: adjustment,
                    scaleLight: light,
                    toneMapper: toneMapper,
                    dither: dither
                )
            }
        }
    }

    /// Up, down, and 1:1 on an EDR display, an SDR one, and an image.
    static let targets: [(size: PixelSize, headroom: Double, capability: OutputCapability)] = [
        (PixelSize(width: 3840, height: 2160), 4, .compositor),
        (PixelSize(width: 1280, height: 720), 1, .compositor),
        (source, 4, .compositor),
        (PixelSize(width: 320, height: 180), 1, .sdr),
    ]

    @Test func everyInvariantHasABreach() {
        #expect(Set(Breach.all.map(\.invariant)) == Set(PlanInvariant.allCases))
    }

    @Test(arguments: Breach.all)
    func checksEachInvariant(_ breach: Breach) throws {
        let compiled = try breach.base.compile()
        #expect(PlanInvariants.violations(of: compiled.plan, nodes: compiled.nodes).isEmpty, "The base plan is valid")
        var plan = compiled.plan
        var nodes = compiled.nodes
        breach.edit(&plan, &nodes)
        let violated = Set(PlanInvariants.violations(of: plan, nodes: nodes).map(\.invariant))
        #expect(violated.contains(breach.invariant), "Violated \(violated)")
    }
}

/// A plan edited to break `invariant`, as a runtime no longer rejects it.
struct Breach: Sendable, CustomTestStringConvertible {
    enum Base: Sendable {
        /// 4:2:0 SDR, one pass.
        case minimal
        /// `minimal` with overlays.
        case overlaid
        /// 4:2:2 SDR, one pass.
        case yuv422
        /// 4:4:4 SDR, one pass.
        case yuv444
        /// SDR with an adjustment.
        case adjusted
        /// PQ tone mapped by the graph to SDR white, with overlays.
        case toneMapped
        /// PQ tone mapped by the graph to the headroom.
        case headroom
        /// A `main` node: three passes, with overlays.
        case node
        /// A sigmoid scaler: three passes.
        case scaler

        func compile() throws -> DisplayGraph.Compiled {
            let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
            let output = PixelSize(width: 1280, height: 720)
            func input(_ format: VideoPixelFormat, _ color: ColorInfo = ColorInfo(range: .limited), size: PixelSize = output) -> DisplayGraphInput {
                DisplayGraphInput(source: StreamSpec(size: PlanInvariantTests.source, pixelFormat: format, color: color, geometry: .identity), outputSize: size)
            }
            var nodes: [StubNode] = []
            var value: DisplayGraphInput
            switch self {
            case .minimal: value = input(.nv12)
            case .overlaid:
                value = input(.nv12)
                value.overlay = true
            case .yuv422: value = input(.p210)
            case .yuv444: value = input(.nv24)
            case .adjusted:
                value = input(.nv12)
                value.options.adjustment = UserColorAdjustment(contrast: 10)
            case .toneMapped, .headroom:
                value = input(.p010, pq)
                value.options.toneMapper = .bt2390
                value.headroom = self == .headroom ? 4 : 1
                value.overlay = self == .toneMapped
            case .node:
                value = input(.nv12)
                value.overlay = true
                nodes = [StubNode("invert", at: .main)]
            case .scaler:
                value = input(.nv12, size: PixelSize(width: 3840, height: 2160))
                nodes = [StubNode.scaler()]
            }
            return try DisplayGraph.compile(value, nodes: DisplayNodes(runtime: StubNode.runtime, nodes: nodes))
        }
    }

    var name: String
    var invariant: PlanInvariant
    var base: Base
    var edit: @Sendable (inout DisplayPlan, inout [any ShaderNode]) -> Void

    var testDescription: String { name }

    init(_ name: String, _ invariant: PlanInvariant, _ base: Base, edit: @escaping @Sendable (inout DisplayPlan, inout [any ShaderNode]) -> Void) {
        self.name = name
        self.invariant = invariant
        self.base = base
        self.edit = edit
    }

    /// Edits only fused pass `index` of the plan.
    init(_ name: String, _ invariant: PlanInvariant, _ base: Base, pass index: Int = 0, edit: @escaping @Sendable (inout FusedPass) -> Void) {
        self.init(name, invariant, base) { plan, _ in
            guard case .fused(var pass) = plan.passes[index] else { preconditionFailure("Pass \(index) is not fused") }
            edit(&pass)
            plan.passes[index] = .fused(pass)
        }
    }

    static let all: [Self] = [
        Self("first pass reads a texture", .passes, .minimal) { $0.fetch = .texture(.main) },
        Self("last pass writes a texture", .passes, .minimal) { $0.output = .texture(.main) },
        Self("pass reads a texture no pass wrote", .textures, .node, pass: 2) { $0.fetch = .texture(.linear) },
        Self("one pass writes OUTPUT", .writesOutput, .overlaid) { plan, _ in plan.writesOutput = true },
        Self("node not in nodes", .nodes, .node) { _, nodes in nodes = [] },
        Self("upsampling 4:2:2 as 4:2:0", .sourceSteps, .yuv422) { pass in
            pass.edit { $0.chromaUpsample?.subsampling = .yuv420 }
        },
        Self("4:2:0 without upsampling", .sourceSteps, .minimal) { pass in pass.edit { $0.chromaUpsample = nil } },
        Self("4:4:4 upsampled", .sourceSteps, .yuv444) { pass in
            pass.edit { $0.chromaUpsample = .init(subsampling: .yuv444, location: .left) }
        },
        Self("yuvToRGB at another bit depth", .sourceSteps, .minimal) { pass in pass.edit { $0.yuvToRGB.bitDepth = 10 } },
        Self("colorAdjust in PQ light of SDR", .sourceSteps, .adjusted) { pass in pass.edit { $0.colorAdjust?.transfer = .smpte2084 } },
        Self("colorAdjust gamma 0", .sourceSteps, .adjusted) { pass in pass.edit { $0.colorAdjust?.gamma = 0 } },
        Self("toneMap over the PQ signal", .light, .toneMapped) { $0.linearize = nil },
        Self("linearize from another transfer function", .light, .toneMapped) { $0.linearize = .init(transfer: .bt709) },
        Self("unsigmoidize after sigmoidize", .light, .scaler) { $0.unsigmoidize = .standard },
        Self("delinearize after linearize", .light, .scaler) { $0.delinearize = .init(transfer: .bt709) },
        Self("encode after delinearize", .light, .toneMapped) { $0.delinearize = .init(transfer: .smpte2084) },
        Self("overlay without chromaticities", .output, .toneMapped) { $0.overlay?.primaries = .smpte431 },
        Self("encode from primaries without chromaticities", .output, .toneMapped) { $0.encode?.sourcePrimaries = .smpte431 },
        Self("encode with another curve", .output, .toneMapped) { $0.encode?.curve = .linear },
        Self("compositor tone maps SDR", .output, .minimal) { plan, _ in
            plan.output.color.toneMapping = .compositor(HDRMetadata())
        },
        Self("dither to 12 bits", .dither, .adjusted) { $0.dither = .init(bitDepth: 12) },
        Self("dither into a texture", .dither, .node, pass: 0) { $0.dither = .init(bitDepth: 8) },
        Self("source peak 0", .toneMap, .toneMapped) { $0.toneMap?.sourcePeak = 0 },
        Self("headroom target into SDR", .toneMap, .toneMapped) { $0.toneMap?.targetPeak = nil },
        Self("SDR white target into the headroom", .toneMap, .headroom) { $0.toneMap?.targetPeak = 203 },
    ]
}

extension FusedPass {
    /// Edits its source steps.
    mutating func edit(_ edit: (inout SourceSteps) -> Void) {
        guard case .source(var steps) = fetch else { preconditionFailure("Not the first pass") }
        edit(&steps)
        fetch = .source(steps)
    }
}
