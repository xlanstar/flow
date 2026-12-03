@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Testing

/// `SupportedSteps` (`DisplayRuntime.supportedSteps`, docs/architecture/rendering.md#runtime-介面): plans of only the
/// steps a runtime runs.
struct SupportedStepsTests {
    static func without(_ kinds: DisplayStep.Kind...) -> Set<DisplayStep.Kind> {
        Set(DisplayStep.Kind.allCases).subtracting(kinds)
    }

    static func compile(
        _ input: DisplayGraphInput,
        without kinds: Set<DisplayStep.Kind>,
        nodes: [any RenderNode] = []
    ) throws(DisplayGraphError) -> DisplayGraph.Compiled {
        let offered = nodes.isEmpty ? nil : DisplayNodes(runtime: StubNode.runtime, nodes: nodes)
        return try DisplayGraph.compile(input, nodes: offered, supportedSteps: SupportedSteps(kinds))
    }

    @Test("One bit per kind fits")
    func kindsFitTheMask() {
        #expect(DisplayStep.Kind.allCases.count <= UInt16.bitWidth)
    }

    @Test("Every kind is all of them; fewer contain only those")
    func containsItsKinds() {
        #expect(SupportedSteps(Set(DisplayStep.Kind.allCases)) == .all)
        let some = SupportedSteps([.yuvToRGB, .dither])
        #expect(DisplayStep.Kind.allCases.filter(some.contains) == [.yuvToRGB, .dither])
    }

    @Test("A required step the plan needs rejects it", arguments: [DisplayStep.Kind.chromaUpsample, .yuvToRGB, .scale])
    func requiredStepRejectsThePlan(kind: DisplayStep.Kind) {
        #expect(throws: DisplayGraphError.unsupportedStep(kind)) {
            try Self.compile(DisplayNodeTests.input(), without: Self.without(kind))
        }
        #expect(DisplayGraphError.unsupportedStep(kind).description == "the display runtime has no \(kind) step")
    }

    @Test("Without chromaUpsample, sources without subsampled chroma still compile", arguments: [VideoPixelFormat.nv24, .gray])
    func chromaUpsampleOnlyWhereNeeded(format: VideoPixelFormat) throws {
        var input = DisplayNodeTests.input()
        input.source.pixelFormat = format
        #expect(try Self.compile(input, without: Self.without(.chromaUpsample)).plan == DisplayGraph.compile(input).plan)
    }

    @Test("Without colorAdjust, adjustments are left out as at neutral")
    func colorAdjustIsLeftOut() throws {
        let adjusted = DitherTests.input(adjusted: true)
        #expect(try Self.compile(adjusted, without: Self.without(.colorAdjust)).plan == DisplayGraph.compile(DitherTests.input()).plan)
    }

    @Test("Without dither, the built-in dither is left out")
    func ditherIsLeftOut() throws {
        let plan = try Self.compile(DitherTests.input(dither: .ordered), without: Self.without(.dither)).plan
        #expect(try plan == DisplayGraph.compile(DitherTests.input(dither: .no)).plan)
    }

    @Test(
        "Without a step of the scale light, the scale node resamples in gamma; nodes at linear and sigmoid are left out",
        arguments: [
            (ScaleLight.linear, DisplayStep.Kind.delinearize),
            (.sigmoid, .linearize),
            (.sigmoid, .sigmoidize),
            (.sigmoid, .unsigmoidize),
        ]
    )
    func scaleLightIsLeftOut(light: ScaleLight, missing: DisplayStep.Kind) throws {
        var input = DisplayNodeTests.input()
        // Upscaled, so sigmoid stays sigmoid.
        input.outputSize = PixelSize(width: 3840, height: 2160)
        input.options.scaleLight = light
        let compiled = try Self.compile(input, without: Self.without(missing), nodes: [
            StubNode.scaler(),
            StubNode("linear", at: .linear, colorSpace: .linearRGB),
            StubNode("sigmoid", at: .sigmoid),
        ])
        input.options.scaleLight = .gamma
        #expect(try compiled.plan == DisplayNodeTests.compile([StubNode.scaler()], input: input).plan)
        #expect(compiled.skipped == [
            SkippedNode(id: "linear", reason: "the runtime has no \(missing)"),
            SkippedNode(id: "sigmoid", reason: "the runtime has no \(missing)"),
        ])
    }

    @Test(
        "Without a step of the graph's tone mapping, the compositor tone maps; tonemap nodes are left out",
        arguments: [DisplayStep.Kind.linearize, .toneMap, .encode]
    )
    func toneMappingFallsBackToTheCompositor(missing: DisplayStep.Kind) throws {
        let hable = StubNode("hable", at: .tonemap, colorSpace: .linearRGB)
        let compiled = try Self.compile(ToneMapTests.input(toneMapper: .bt2390), without: Self.without(missing), nodes: [hable])
        #expect(compiled.toneMapper == "system")
        #expect(try compiled.plan == ToneMapTests.compile(ToneMapTests.input(toneMapper: .system)).plan)
        #expect(compiled.skipped == [SkippedNode(id: "hable", reason: "the runtime has no \(missing)")])
    }

    @Test("Where the compositor cannot tone map either, the plan is rejected", arguments: [DisplayStep.Kind.linearize, .toneMap, .encode])
    func toneMappingRejectsThePlan(missing: DisplayStep.Kind) {
        #expect(throws: DisplayGraphError.unsupportedStep(missing)) {
            try Self.compile(ToneMapTests.input(capability: ToneMapTests.plain, toneMapper: .auto), without: Self.without(missing))
        }
    }

    @Test("Without overlay, the plan composites none, as without a subtitle renderer")
    func overlayIsLeftOut() throws {
        let compiled = try Self.compile(DisplayNodeTests.input(overlay: true), without: Self.without(.overlay))
        #expect(try compiled.plan == DisplayGraph.compile(DisplayNodeTests.input()).plan)
        #expect(!compiled.plan.writesOutput)
    }
}
