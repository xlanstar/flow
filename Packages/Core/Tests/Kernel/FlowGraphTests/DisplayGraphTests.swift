@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Foundation
import Testing

extension DisplayGraph {
    static func plan(_ input: DisplayGraphInput) throws -> DisplayPlan {
        try compile(input).plan
    }
}

extension DisplayPass {
    /// Its steps if it is fused.
    var fused: FusedPass? {
        if case .fused(let pass) = self { pass } else { nil }
    }
}

extension FusedPass {
    /// Its source steps, if it fetches the source.
    var source: SourceSteps? {
        if case .source(let steps) = fetch { steps } else { nil }
    }
}

struct DisplayGraphTests {
    @Test func minimalPlanFusesEverythingIntoOnePass() throws {
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .nv12,
                color: ColorInfo(),
                geometry: .identity
            ),
            outputSize: PixelSize(width: 1920, height: 1080)
        ))
        let pass = try #require(plan.passes.first?.fused)
        #expect(plan.passes[0].input == nil)
        // The source's planes, sampled at output coordinates.
        #expect(pass == FusedPass(
            fetch: .source(.init(
                chromaUpsample: .init(subsampling: .yuv420, location: .left),
                yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 8)
            )),
            scale: true,
            output: .target
        ))
        // Unspecified color resolves to BT.709 for HD.
        #expect(plan.source.color.matrix == .bt709)
        #expect(DisplayGraph.cost(of: plan).bytesReadPerFrame == 1920 * 1080 * 3 / 2)
        #expect(DisplayGraph.cost(of: plan).bytesWrittenPerFrame == 1920 * 1080 * 4)
        #expect(!plan.writesOutput)
    }

    @Test func userRotationCombinesWithFrameRotation() throws {
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .nv12,
                color: .bt709,
                geometry: FrameGeometry(rotation: .clockwise90)
            ),
            options: RenderOptions(rotation: .clockwise180),
            outputSize: PixelSize(width: 1920, height: 1080)
        ))
        #expect(plan.geometry.rotation == .clockwise270)
        #expect(plan.geometry.displaySize == PixelSize(width: 1080, height: 1920))
        // Pillarbox: 1080×1920 into 1920×1080 → 608 wide (607.5 rounded), centered.
        #expect(plan.geometry.destination == PixelRect(x: 656, y: 0, width: 608, height: 1080))
    }

    @Test("A stream and a display target give the input")
    func inputFromSourceAndTarget() {
        let source = StreamSpec(
            size: PixelSize(width: 3840, height: 2160),
            pixelFormat: .p010,
            color: Self.pq,
            hdr: HDRMetadata(maxCLL: 1000),
            geometry: FrameGeometry(rotation: .clockwise90)
        )
        let target = DisplayTarget(size: PixelSize(width: 1280, height: 720), refreshRateRange: 60...120, headroom: 4)
        let options = RenderOptions(rotation: .clockwise180, dither: .no)
        let input = DisplayGraphInput(source: source, options: options, target: target, overlay: true)
        #expect(input == DisplayGraphInput(
            source: source,
            options: options,
            outputSize: target.size,
            headroom: 4,
            capability: target.capability,
            overlay: true
        ))
    }

    /// Plans do not depend on the frame rate, so a change of it alone keeps the pipeline.
    @Test func frameRateLeavesThePlan() throws {
        var source = StreamSpec(size: PixelSize(width: 1920, height: 1080), pixelFormat: .nv12, color: .bt709, geometry: .identity)
        let unknown = try DisplayGraph.plan(DisplayGraphInput(source: source, outputSize: PixelSize(width: 1280, height: 720)))
        source.frameRate = FrameRate(24_000, 1001)
        let film = try DisplayGraph.plan(DisplayGraphInput(source: source, outputSize: PixelSize(width: 1280, height: 720)))
        source.frameRate = FrameRate(60)
        let retimed = try DisplayGraph.plan(DisplayGraphInput(source: source, outputSize: PixelSize(width: 1280, height: 720)))
        #expect(film == unknown)
        #expect(retimed == unknown)
    }

    @Test(arguments: [
        (PixelSize(width: 1920, height: 1080), PixelSize(width: 1920, height: 1080), PixelRect(x: 0, y: 0, width: 1920, height: 1080)),
        (PixelSize(width: 1920, height: 1080), PixelSize(width: 1024, height: 768), PixelRect(x: 0, y: 96, width: 1024, height: 576)),
        (PixelSize(width: 1920, height: 800), PixelSize(width: 1280, height: 720), PixelRect(x: 0, y: 93, width: 1280, height: 533)),
    ])
    func letterbox(content: PixelSize, output: PixelSize, expected: PixelRect) {
        #expect(DisplayGraph.letterbox(content, in: output) == expected)
    }

    static let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
    static let hlg = ColorInfo(primaries: .bt2020, transfer: .aribStdB67, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)

    struct OutputCase: Sendable {
        var color: ColorInfo
        var bitDepth: Int
        var headroom: Double
        var pixelFormat: DisplayPixelFormat
        var dynamicRange: DynamicRange
        var toneMapping: ToneMapping
    }

    /// docs/architecture/rendering.md#output-color
    @Test(arguments: [
        // SDR keeps 8 bits unless the source has more, in BGR order for direct scan-out; no EDR, nothing to tone map.
        OutputCase(color: .bt709, bitDepth: 8, headroom: 4, pixelFormat: .bgra8Unorm, dynamicRange: .standard, toneMapping: .none),
        OutputCase(color: .bt709, bitDepth: 10, headroom: 4, pixelFormat: .bgr10a2Unorm, dynamicRange: .standard, toneMapping: .none),
        // HDR: the compositor tone maps, in RGB order; EDR only where the display has headroom.
        OutputCase(color: pq, bitDepth: 10, headroom: 1, pixelFormat: .rgb10a2Unorm, dynamicRange: .standard, toneMapping: .compositor(HDRMetadata())),
        OutputCase(color: pq, bitDepth: 10, headroom: 4, pixelFormat: .rgb10a2Unorm, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())),
        OutputCase(color: pq, bitDepth: 8, headroom: 4, pixelFormat: .rgb10a2Unorm, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())),
        OutputCase(color: hlg, bitDepth: 10, headroom: 16, pixelFormat: .rgb10a2Unorm, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata())),
    ])
    func outputFollowsSourceAndHeadroom(_ testCase: OutputCase) throws {
        let output = try DisplayGraph.output(
            for: testCase.color, bitDepth: testCase.bitDepth, hdr: nil, headroom: testCase.headroom, capability: .compositor
        )
        #expect(output.pixelFormat == testCase.pixelFormat)
        #expect(output.color.primaries == testCase.color.primaries)
        #expect(output.color.transfer == testCase.color.transfer)
        #expect(output.color.dynamicRange == testCase.dynamicRange)
        #expect(output.color.toneMapping == testCase.toneMapping)
    }

    /// docs/architecture/rendering.md#output-color: either 10-bit order where the capability has only one.
    @Test(arguments: [
        (false, DisplayPixelFormat.rgb10a2Unorm, DisplayPixelFormat.rgb10a2Unorm),
        (true, .bgr10a2Unorm, .bgr10a2Unorm),
        (false, .bgr10a2Unorm, .bgr10a2Unorm),
        (true, .rgb10a2Unorm, .rgb10a2Unorm),
    ])
    func tenBitsFallBackToTheOtherOrder(compositorToneMaps: Bool, only: DisplayPixelFormat, expected: DisplayPixelFormat) throws {
        let capability = OutputCapability(colorSpaces: OutputColorSpace.standard, pixelFormats: [.bgra8Unorm, only], toneMapsHDR: true)
        #expect(try DisplayGraph.fixedPointFormat(tenBits: true, compositorToneMaps: compositorToneMaps, in: capability) == expected)
    }

    @Test func hdrMetadataReachesTheCompositor() throws {
        let hdr = HDRMetadata(displayLuminance: 0.005...4000, maxCLL: 3000, maxFALL: 500)
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 3840, height: 2160),
                pixelFormat: .p010,
                color: Self.pq,
                hdr: hdr,
                geometry: .identity
            ),
            outputSize: PixelSize(width: 1920, height: 1080),
            headroom: 8
        ))
        #expect(plan.output.color.toneMapping == .compositor(hdr))
        #expect(plan.output.color.dynamicRange == .extended)
        #expect(DisplayGraph.cost(of: plan).bytesWrittenPerFrame == 1920 * 1080 * 4)
    }

    @Test func headroomOnlyMattersForHDR() throws {
        func plan(_ color: ColorInfo, headroom: Double) throws -> DisplayPlan {
            try DisplayGraph.plan(DisplayGraphInput(
                source: StreamSpec(
                    size: PixelSize(width: 64, height: 64),
                    pixelFormat: .p010,
                    color: color,
                    geometry: .identity
                ),
                outputSize: PixelSize(width: 64, height: 64), headroom: headroom
            ))
        }
        // Moving between EDR displays keeps the plan, so the pipeline is not rebuilt.
        #expect(try plan(Self.pq, headroom: 2) == plan(Self.pq, headroom: 16))
        #expect(try plan(.bt709, headroom: 1) == plan(.bt709, headroom: 16))
        #expect(try plan(Self.pq, headroom: 1) != plan(Self.pq, headroom: 2))
    }

    static func compile(
        _ format: VideoPixelFormat,
        color: ColorInfo = .bt709,
        hdr: HDRMetadata? = nil,
        headroom: Double = 1
    ) throws -> DisplayPlan {
        try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: format,
                color: color,
                hdr: hdr,
                geometry: .identity
            ),
            outputSize: PixelSize(width: 1280, height: 720), headroom: headroom
        ))
    }

    @Test(arguments: [TransferCharacteristics.smpte2084, .aribStdB67])
    func imageMapsHDRToSDR(_ transfer: TransferCharacteristics) throws {
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 3840, height: 2160),
                pixelFormat: .p010,
                color: ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .limited),
                hdr: HDRMetadata(displayLuminance: 0.0001...4000, maxCLL: 0),
                geometry: .identity
            ),
            options: RenderOptions(dither: .no),
            outputSize: PixelSize(width: 320, height: 180),
            headroom: 4,
            capability: .sdr
        ))
        let pass = try #require(plan.passes.first?.fused)
        #expect(plan.passes.count == 1)
        // Display light, BT.2390 to SDR white, then the sRGB curve in the source's primaries.
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb", "scale", "linearize", "toneMap", "encode"]])
        #expect(pass.linearize == .init(transfer: transfer))
        #expect(pass.toneMap == .init(sourcePeak: transfer == .smpte2084 ? 4000 : 1000, targetPeak: 203))
        #expect(pass.encode == .init(sourcePrimaries: .bt2020, primaries: .bt2020, curve: .srgb))
        #expect(plan.output.pixelFormat == .bgra8Unorm)
        #expect(plan.output.color == OutputColor(primaries: .bt2020, transfer: .srgb))
    }

    @Test func imageKeepsSDRAsIs() throws {
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .p010,
                color: .bt709,
                geometry: .identity
            ),
            options: RenderOptions(dither: .no),
            outputSize: PixelSize(width: 320, height: 180),
            capability: .sdr
        ))
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb", "scale"]])
        #expect(plan.output.pixelFormat == .bgra8Unorm)
        #expect(plan.output.color == OutputColor(primaries: .bt709, transfer: .bt709))
    }

    @Test(arguments: [
        (HDRMetadata?.none, 1000.0),
        (HDRMetadata(maxCLL: 600), 600.0),
        (HDRMetadata(displayLuminance: 0.005...4000), 4000.0),
        (HDRMetadata(displayLuminance: 0.005...4000, maxCLL: 2000), 2000.0),
        (HDRMetadata(maxCLL: 100), 203.0),
        (HDRMetadata(maxCLL: 20_000), 10_000.0),
    ] as [(HDRMetadata?, Double)])
    func sourcePeakPrefersContentLightLevel(_ hdr: HDRMetadata?, _ expected: Double) {
        #expect(DisplayGraph.sourcePeak(.smpte2084, hdr: hdr) == expected)
    }

    @Test func hlgCarriesNoStaticMetadata() throws {
        let hdr = HDRMetadata(displayLuminance: 0.005...1000, maxCLL: 1000)
        let output = try Self.compile(.p010, color: Self.hlg, hdr: hdr, headroom: 4).output.color
        #expect(output.toneMapping == .compositor(HDRMetadata()))
        #expect(output.isValid)
    }

    /// The metadata describes the drawable, whose peak an adjustment moves.
    @Test func adjustmentMovesContentLightLevel() throws {
        let hdr = HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400)
        func metadata(_ adjustment: UserColorAdjustment) throws -> HDRMetadata {
            let plan = try DisplayGraph.plan(DisplayGraphInput(
                source: StreamSpec(
                    size: PixelSize(width: 64, height: 64),
                    pixelFormat: .p010,
                    color: Self.pq,
                    hdr: hdr,
                    geometry: .identity
                ),
                options: RenderOptions(adjustment: adjustment), outputSize: PixelSize(width: 64, height: 64), headroom: 4
            ))
            #expect(plan.output.color.isValid)
            guard case .compositor(let metadata) = plan.output.color.toneMapping else {
                Issue.record("HDR not tone mapped by the compositor")
                return HDRMetadata()
            }
            return metadata
        }
        #expect(try metadata(.neutral) == hdr)
        let brighter = try metadata(UserColorAdjustment(brightness: 20))
        #expect(brighter.maxCLL > 1000)
        #expect(brighter.maxFALL == 0)
        #expect(brighter.displayLuminance == hdr.displayLuminance)
        #expect(try metadata(UserColorAdjustment(contrast: -50)).maxCLL < 1000)
        #expect(try metadata(UserColorAdjustment(brightness: 100, contrast: 100, saturation: 100)).maxCLL == 10_000)
        // Nothing left above black, but overlays still draw at SDR white.
        #expect(try metadata(UserColorAdjustment(contrast: -100)).maxCLL == 203)
    }

    @Test func chromaUpsampleFollowsSubsampling() throws {
        let p210 = try Self.compile(.p210)
        #expect(DisplayNodeTests.operations(p210) == [["chroma", "rgb", "scale"]])
        #expect(p210.passes.first?.fused?.source == .init(
            chromaUpsample: .init(subsampling: .yuv422, location: .left),
            yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 10)
        ))
        #expect(p210.output.pixelFormat == .bgr10a2Unorm)

        // 4:4:4 chroma is already at luma size.
        let nv24 = try Self.compile(.nv24)
        #expect(DisplayNodeTests.operations(nv24) == [["rgb", "scale"]])
        #expect(nv24.passes.first?.fused?.source?.yuvToRGB == .init(matrix: .bt709, range: .limited, bitDepth: 8))

        // Three planes: Cb and Cr are separate planes of the source, upsampled as in two planes.
        let yuv420p = try Self.compile(.yuv420p)
        #expect(yuv420p.passes.first?.fused?.source == .init(
            chromaUpsample: .init(subsampling: .yuv420, location: .left),
            yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 8)
        ))
        #expect(try DisplayNodeTests.operations(Self.compile(.yuv444p)) == [["rgb", "scale"]])

        // Luma only has no chroma to upsample.
        let gray10 = try Self.compile(.gray10)
        #expect(DisplayNodeTests.operations(gray10) == [["rgb", "scale"]])
        #expect(gray10.passes.first?.fused?.source?.yuvToRGB == .init(matrix: .bt709, range: .limited, bitDepth: 10))
    }

    @Test(arguments: VideoPixelFormat.allCases)
    func bytesReadMatchPixelFormat(_ format: VideoPixelFormat) throws {
        let plan = try Self.compile(format)
        #expect(DisplayGraph.cost(of: plan).bytesReadPerFrame == format.byteCount(for: PixelSize(width: 1920, height: 1080)))
    }

    @Test(arguments: [
        (VideoPixelFormat.nv16, DisplayPixelFormat.bgra8Unorm),
        (.nv24, .bgra8Unorm),
        (.p210, .bgr10a2Unorm),
        (.p410, .bgr10a2Unorm),
        (.gray, .bgra8Unorm),
        (.gray10, .bgr10a2Unorm),
        (.yuv420p, .bgra8Unorm),
        (.yuv422p, .bgra8Unorm),
        (.yuv444p, .bgra8Unorm),
        (.yuv420p10, .bgr10a2Unorm),
        (.yuv444p10, .bgr10a2Unorm),
    ])
    func sdrOutputIgnoresSubsampling(format: VideoPixelFormat, expected: DisplayPixelFormat) throws {
        let output = try Self.compile(format).output
        #expect(output.pixelFormat == expected)
        #expect(output.color.dynamicRange == .standard)
        #expect(output.color.toneMapping == .none)
    }

    @Test func hdrOutputIgnoresSubsampling() throws {
        let hdr = HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400)
        let p210 = try Self.compile(.p210, color: Self.pq, hdr: hdr, headroom: 4).output
        let p010 = try Self.compile(.p010, color: Self.pq, hdr: hdr, headroom: 4).output
        #expect(p210 == p010)
        #expect(p210.pixelFormat == .rgb10a2Unorm)
        #expect(p210.color.dynamicRange == .extended)
        #expect(p210.color.toneMapping == .compositor(hdr))

        let nv24 = try Self.compile(.nv24, color: Self.hlg, headroom: 1).output
        #expect(nv24.pixelFormat == .rgb10a2Unorm)
        #expect(nv24.color.dynamicRange == .standard)
        #expect(nv24.color.toneMapping == .compositor(HDRMetadata()))
    }

    @Test func rejectsEmptySizes() {
        #expect(throws: DisplayGraphError.emptyOutput) {
            try DisplayGraph.plan(DisplayGraphInput(
                source: StreamSpec(
                    size: PixelSize(width: 2, height: 2),
                    pixelFormat: .nv12,
                    color: ColorInfo(),
                    geometry: .identity
                ),
                outputSize: .zero
            ))
        }
    }
}

/// docs/architecture/rendering.md#pass-splitting split rules on hypothetical step lists.
struct PassSplitterTests {
    static let size = PixelSize(width: 100, height: 100)
    static let source = LogicalStep(
        operation: .source(.init(
            chromaUpsample: .init(subsampling: .yuv420, location: .left),
            yuvToRGB: .init(matrix: .bt709, range: .limited, bitDepth: 8)
        )),
        size: size
    )
    static let scale = LogicalStep(operation: .scale(sampler: nil), size: PixelSize(width: 200, height: 200))
    static let linearize = LogicalStep(operation: .linearize(.init(transfer: .bt709)), size: size)
    static let delinearize = LogicalStep(operation: .delinearize(.init(transfer: .bt709)), size: size)
    static let overlay = LogicalStep(operation: .overlay(.init(primaries: .bt709, curve: .srgb, hdrWhite: DisplayStep.sdrWhite)), size: size)
    static let sampler = LogicalStep(operation: .node(.init(index: 1, id: "sampler", isSampler: true)), size: size)
    /// A node in a pass of its own.
    static let node = LogicalStep(operation: .node(.init(index: 0, id: "node")), size: PixelSize(width: 200, height: 200))

    @Test("`FusedField` lists the fields of `FusedPass` in order")
    func fieldsFollowFusedPass() {
        let labels = Mirror(reflecting: FusedPass(fetch: .texture(.main), output: .target)).children.compactMap(\.label)
        #expect(labels == FusedField.allCases.map { "\($0)" } + ["output"])
    }

    @Test func samplerStartsAPassThatWritesATexture() {
        let layout = PassSplitter.split([.step(Self.source), .hook(.main), .step(Self.sampler), .step(Self.scale)])
        // source | sampler | scale: a bilinear scale does not join a pass a sampler fetches.
        #expect(DisplayNodeTests.operations(layout.passes) == [["chroma", "rgb"], ["sampler"], ["scale"]])
        // Both passes end at the main hook; the second result is numbered so each name is written once.
        let main2 = DisplayTextureName("MAIN2")
        #expect(layout.passes.map(\.output) == [.texture(.main), .texture(main2), .target])
        #expect(layout.passes.map(\.input) == [nil, .main, main2])
        #expect(layout.textures == [
            DisplayTexture(name: .main, size: Self.size, pixelFormat: .rgba16Float),
            DisplayTexture(name: main2, size: Self.size, pixelFormat: .rgba16Float),
        ])
    }

    struct FieldCase: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var steps: [LogicalStep]
        var passes: [[String]]
    }

    static let fieldCases = [
        FieldCase(
            testDescription: "Fields in order join",
            steps: [source, scale, linearize, overlay],
            passes: [["chroma", "rgb", "scale", "linearize", "overlay"]]
        ),
        FieldCase(
            testDescription: "A scale after a light step starts a pass",
            steps: [source, linearize, scale],
            passes: [["chroma", "rgb", "linearize"], ["scale"]]
        ),
        FieldCase(
            testDescription: "A field before one set starts a pass",
            steps: [source, delinearize, linearize],
            passes: [["chroma", "rgb", "delinearize"], ["linearize"]]
        ),
        FieldCase(testDescription: "A field set starts a pass", steps: [source, overlay, overlay], passes: [["chroma", "rgb", "overlay"], ["overlay"]]),
        FieldCase(
            testDescription: "A sampler starts a pass",
            steps: [source, linearize, sampler, delinearize],
            passes: [["chroma", "rgb", "linearize"], ["sampler", "delinearize"]]
        ),
        FieldCase(testDescription: "A node runs alone", steps: [source, node, delinearize], passes: [["chroma", "rgb"], ["node"], ["delinearize"]]),
    ]

    @Test(arguments: fieldCases)
    func joinsWhereTheFieldIsFreeAndLater(_ testCase: FieldCase) {
        // A hook after the first step names what the passes write.
        let entries = [StepEntry.step(testCase.steps[0]), .hook(.main)] + testCase.steps.dropFirst().map(StepEntry.step)
        #expect(DisplayNodeTests.operations(PassSplitter.split(entries).passes) == testCase.passes)
    }

    @Test("`namesPicture` is whether the hook names the picture, so `StepBuilder` marks only those", arguments: Hook.allCases)
    func namesPictureFollowsTheTextures(_ hook: Hook) {
        #expect(hook.namesPicture == (hook.arrivingTexture != nil || hook.leavingTexture != nil))
    }

    @Test func passEndsAtTheHookAfterItsLastStep() {
        let layout = PassSplitter.split([.step(Self.source), .hook(.main), .step(Self.linearize), .hook(.linear), .step(Self.node)])
        #expect(DisplayNodeTests.operations(layout.passes) == [["chroma", "rgb", "linearize"], ["node"]])
        #expect(layout.passes.map(\.output) == [.texture(.linear), .target])
    }

    struct NamingCase: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var entries: [StepEntry]
        var textures: [String]
    }

    /// docs/architecture/rendering.md#texture-table: one rule, whatever the steps between the hooks.
    static let namingCases = [
        NamingCase(
            testDescription: "scale names nothing: the picture keeps the name of the hook before",
            entries: [.step(source), .hook(.main), .hook(.scale), .step(node), .step(scale)],
            textures: ["MAIN", "SCALED"]
        ),
        NamingCase(
            testDescription: "A step after scale writes SCALED",
            entries: [.step(source), .hook(.main), .hook(.scale), .step(scale), .step(node)],
            textures: ["SCALED"]
        ),
        NamingCase(
            testDescription: "A step after tonemap writes OUTPUT, which the table numbers",
            entries: [
                .step(source), .hook(.main), .hook(.scale), .step(scale), .hook(.scaled), .hook(.tonemap), .step(node), .step(overlay),
            ],
            textures: ["SCALED", "OUTPUT2"]
        ),
        NamingCase(
            testDescription: "Of the hooks a pass ends at, the last names it",
            entries: [.step(source), .hook(.main), .hook(.scale), .step(scale), .hook(.scaled), .hook(.output), .step(node)],
            textures: ["OUTPUT2"]
        ),
        NamingCase(
            testDescription: "dither names nothing: a dither node reads OVERLAY",
            entries: [
                .step(source), .hook(.main), .hook(.scale), .step(scale), .hook(.scaled), .hook(.output), .hook(.overlay), .hook(.dither),
                .step(node),
            ],
            textures: ["OVERLAY"]
        ),
    ]

    @Test(arguments: namingCases)
    func namesEachTextureByTheLastHookItsPictureReached(_ testCase: NamingCase) {
        let layout = PassSplitter.split(testCase.entries)
        #expect(layout.textures.map(\.name.rawValue) == testCase.textures)
        #expect(layout.passes.last?.output == .target)
    }

    // MARK: Cost

    static let first = DisplayTextureName("A")
    static let second = DisplayTextureName("B")
    static let third = DisplayTextureName("C")

    /// 10×10 NV12 through textures A (800 B), B (1600 B), and C (800 B), in that order, to a 10×10 `bgra8Unorm` target;
    /// the last pass reads `lastReads`.
    static func chain(lastReads: DisplayTextureName = third) throws -> DisplayPlan {
        var plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 10, height: 10),
                pixelFormat: .nv12,
                color: .bt709,
                geometry: .identity
            ),
            outputSize: PixelSize(width: 10, height: 10)
        ))
        let fetch = try #require(plan.passes[0].fused).fetch
        plan.passes = [
            .fused(FusedPass(fetch: fetch, scale: true, output: .texture(first))),
            .fused(FusedPass(fetch: .texture(first), output: .texture(second))),
            .fused(FusedPass(fetch: .texture(second), output: .texture(third))),
            .fused(FusedPass(fetch: .texture(lastReads), output: .target)),
        ]
        plan.textures = [
            DisplayTexture(name: first, size: PixelSize(width: 10, height: 10), pixelFormat: .rgba16Float),
            DisplayTexture(name: second, size: PixelSize(width: 20, height: 10), pixelFormat: .rgba16Float),
            DisplayTexture(name: third, size: PixelSize(width: 10, height: 10), pixelFormat: .rgba16Float),
        ]
        return plan
    }

    @Test func texturesAliasAfterTheirLastReader() throws {
        let chain = try Self.chain()
        #expect(chain.lifetime(of: Self.first) == 0...1)
        #expect(chain.lifetime(of: DisplayTextureName("D")) == nil)
        // A and B, then B and C, are alive at once.
        #expect(DisplayGraph.cost(of: chain).textureBytesPeak == 2400)

        // A pass reading an earlier texture (mpv `BIND`) keeps it alive until then: A, B, and C in pass 2.
        let bound = try Self.chain(lastReads: Self.first)
        #expect(bound.lifetime(of: Self.first) == 0...3)
        #expect(bound.lifetime(of: Self.third) == 2...2)
        #expect(DisplayGraph.cost(of: bound).textureBytesPeak == 3200)
    }

    @Test func costCountsEveryRead() throws {
        let source = 150
        let target = 400
        let chain = try DisplayGraph.cost(of: Self.chain())
        #expect(chain.passCount == 4)
        #expect(chain.bytesReadPerFrame == source + 3200)
        #expect(chain.bytesWrittenPerFrame == target + 3200)
        // Pass 3 reads A instead of C.
        let bound = try DisplayGraph.cost(of: Self.chain(lastReads: Self.first))
        #expect(bound.bytesReadPerFrame == source + 3200)
        #expect(bound.bytesWrittenPerFrame == chain.bytesWrittenPerFrame)
        let rereading = try DisplayGraph.cost(of: Self.chain(lastReads: Self.second))
        #expect(rereading.bytesReadPerFrame == source + 3200 - 800 + 1600)
    }

    @Test func compileReturnsThePlanCost() throws {
        let compiled = try DisplayGraph.compile(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .nv12,
                color: .bt709,
                geometry: .identity
            ),
            outputSize: PixelSize(width: 1280, height: 720)
        ))
        #expect(compiled.cost == DisplayGraph.cost(of: compiled.plan))
        #expect(compiled.cost == DisplayCost(
            passCount: 1, textureBytesPeak: 0, bytesReadPerFrame: 1920 * 1080 * 3 / 2, bytesWrittenPerFrame: 1280 * 720 * 4
        ))
    }

    // MARK: Color adjustment (VID-09)

    static func adjusted(_ adjustment: UserColorAdjustment, color: ColorInfo = .bt709) throws -> DisplayPlan {
        try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .p010,
                color: color,
                geometry: .identity
            ),
            options: RenderOptions(adjustment: adjustment), outputSize: PixelSize(width: 1280, height: 720)
        ))
    }

    @Test("Neutral adjustments compile the unadjusted plan")
    func neutralAdjustmentIsOmitted() throws {
        #expect(try Self.adjusted(.neutral) == Self.adjusted(UserColorAdjustment(brightness: 0)))
        #expect(try DisplayNodeTests.operations(Self.adjusted(.neutral)) == [["chroma", "rgb", "scale"]])
    }

    @Test("A pointwise step after yuvToRGB, fused into the one pass")
    func adjustmentFollowsConversion() throws {
        let plan = try Self.adjusted(UserColorAdjustment(brightness: 10))
        #expect(plan.passes.count == 1)
        #expect(try DisplayGraph.cost(of: plan) == DisplayGraph.cost(of: Self.adjusted(.neutral)))
        // Adjusted light is no longer on 10-bit codes: dithered into the drawable.
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb", "adjust", "scale", "dither"]])
        #expect(plan.passes.first?.fused?.dither == .init(bitDepth: 10))
    }

    /// mpv `mp_csp_copy_equalizer_values`.
    @Test(arguments: [
        (UserColorAdjustment(brightness: -100), 1.0, 1.0, -1.0, 1.0),
        (UserColorAdjustment(contrast: 100, saturation: -100), 0.0, 2.0, 0.0, 1.0),
        (UserColorAdjustment(brightness: 25, contrast: -50, saturation: 30, gamma: 100), 1.3, 0.5, 0.25, 8.0),
        (UserColorAdjustment(gamma: -100), 1.0, 1.0, 0.0, 0.125),
        (UserColorAdjustment(gamma: 50), 1.0, 1.0, 0.0, 8.0.squareRoot()),
    ])
    func adjustmentFollowsMPV(
        adjustment: UserColorAdjustment,
        saturation: Double,
        contrast: Double,
        brightness: Double,
        gamma: Double
    ) throws {
        let value = try #require(Self.adjusted(adjustment).passes.first?.fused?.source?.colorAdjust)
        #expect(value.transfer == .bt709)
        #expect(abs(value.saturation - saturation) < 1e-12)
        #expect(abs(value.contrast - contrast) < 1e-12)
        #expect(abs(value.brightness - brightness) < 1e-12)
        #expect(abs(value.gamma - gamma) < 1e-12)
    }

    @Test("HDR names its transfer function, which selects the light the runtime adjusts in")
    func hdrAdjustmentCarriesTransfer() throws {
        for transfer in [TransferCharacteristics.smpte2084, .aribStdB67] {
            let color = ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .limited)
            let value = try Self.adjusted(UserColorAdjustment(contrast: 10), color: color).passes.first?.fused?.source?.colorAdjust
            #expect(value == .init(transfer: transfer, saturation: 1, contrast: 1.1, brightness: 0, gamma: 1))
        }
    }

    // MARK: Overlay (SUB-02)

    static func overlaid(_ overlay: Bool, color: ColorInfo = .bt709, adjustment: UserColorAdjustment = .neutral) throws -> DisplayPlan {
        try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .p010,
                color: color,
                geometry: .identity
            ),
            options: RenderOptions(adjustment: adjustment), outputSize: PixelSize(width: 1280, height: 720), headroom: 4, overlay: overlay
        ))
    }

    @Test("Overlays add a last pointwise step to the one pass; without them the plan is the Minimal one")
    func overlayJoinsTheLastPass() throws {
        let plain = try Self.overlaid(false)
        let plan = try Self.overlaid(true)
        #expect(DisplayNodeTests.operations(plain) == [["chroma", "rgb", "scale"]])
        #expect(plan.passes.count == 1)
        #expect(DisplayGraph.cost(of: plan) == DisplayGraph.cost(of: plain))
        #expect(!plan.writesOutput)
        var pass = try #require(plan.passes[0].fused)
        #expect(pass.overlay == .init(primaries: .bt709, curve: .srgb, hdrWhite: DisplayStep.sdrWhite))
        pass.overlay = nil
        var unchanged = plan
        unchanged.passes[0] = .fused(pass)
        #expect(unchanged == plain)
    }

    @Test("Overlays follow color adjustment and keep the output color")
    func overlayFollowsAdjustment() throws {
        let color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
        let adjustment = UserColorAdjustment(contrast: 10)
        let plan = try Self.overlaid(true, color: color, adjustment: adjustment)
        #expect(DisplayNodeTests.operations(plan) == [["chroma", "rgb", "adjust", "scale", "overlay", "dither"]])
        let overlay = try #require(plan.passes[0].overlay)
        #expect(try plan.output == Self.overlaid(false, color: color, adjustment: adjustment).output)
        #expect(overlay == .init(primaries: .bt2020, curve: .smpte2084, hdrWhite: DisplayStep.sdrWhite), "Encoded for the output")
    }

    /// The runtime converts overlays to the output color the plan names, as it never approximates.
    @Test(arguments: [
        (ColorInfo(primaries: .smpte431, transfer: .gamma22, matrix: .bt709, range: .limited), ColorPrimaries.smpte432, DisplayStep.OverlayCurve.srgb),
        (ColorInfo(primaries: .ebu3213, transfer: .aribStdB67, matrix: .bt709, range: .limited), .bt709, .aribStdB67),
    ])
    func overlayTakesTheApproximatedOutput(color: ColorInfo, primaries: ColorPrimaries, curve: DisplayStep.OverlayCurve) throws {
        let plan = try Self.overlaid(true, color: color)
        #expect(plan.passes[0].overlay == .init(primaries: primaries, curve: curve, hdrWhite: DisplayStep.sdrWhite))
        #expect(plan.output.color.primaries == primaries)
    }

    /// ADR 25: `output` is written only where a redraw can skip passes.
    @Test(arguments: [(false, 1, false), (true, 1, false), (false, 3, false), (true, 2, true)])
    func writesOutputOnlyWithOverlayAndPasses(overlay: Bool, passCount: Int, expected: Bool) {
        #expect(DisplayGraph.writesOutput(overlay: overlay, passCount: passCount) == expected)
    }
}
