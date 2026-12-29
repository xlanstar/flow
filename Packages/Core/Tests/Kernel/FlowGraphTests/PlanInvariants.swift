import FlowMedia
import FlowModuleAPI

/// The plan invariants (docs/architecture/rendering.md#plan-invariants): what every plan `FlowGraph` compiles meets, so
/// runtimes rely on it and check only what they cannot run.
enum PlanInvariant: String, CaseIterable, Sendable {
    case passes
    case textures
    case writesOutput
    case nodes
    case sourceSteps
    case light
    case output
    case dither
    case toneMap
}

struct PlanViolation: CustomStringConvertible {
    var invariant: PlanInvariant
    var detail: String

    var description: String { "\(invariant): \(detail)" }
}

/// Checks a plan against `PlanInvariant`; `nodes` are the plan's `DisplayGraph.Compiled.nodes`.
// A class: the checks' messages read the state they record into.
final class PlanInvariants {
    /// The picture's light between steps (docs/architecture/rendering.md#built-in-steps).
    private enum Light: Equatable {
        /// The source's transfer function.
        case signal
        case linear
        case sigmoid(DisplayStep.Sigmoid)
        /// Encoded for the output after the graph tone maps.
        case encoded
    }

    private let plan: DisplayPlan
    private let nodes: [any ShaderNode]
    private var violations: [PlanViolation] = []
    private var light = Light.signal

    static func violations(of plan: DisplayPlan, nodes: [any ShaderNode] = []) -> [PlanViolation] {
        let check = PlanInvariants(plan: plan, nodes: nodes)
        check.run()
        return check.violations
    }

    private init(plan: DisplayPlan, nodes: [any ShaderNode]) {
        self.plan = plan
        self.nodes = nodes
    }

    private func expect(_ condition: Bool, _ invariant: PlanInvariant, _ detail: @autoclosure () -> String) {
        if !condition { violations.append(PlanViolation(invariant: invariant, detail: detail())) }
    }

    private func run() {
        let passes = plan.passes
        expect(!passes.isEmpty, .passes, "no pass")
        var written: Set<DisplayTextureName> = []
        let sourcePass = passes.firstIndex { pass in
            guard case .fused(let fused) = pass else { return false }
            return switch fused.fetch {
            case .source, .sourceTextures: true
            default: false
            }
        }
        expect(sourcePass != nil, .passes, "no pass converts the source")
        for (index, pass) in passes.enumerated() {
            let isLast = index == passes.count - 1
            checkStructure(pass, index: index, isLast: isLast, written: written, sourcePass: sourcePass ?? 0)
            if case .texture(let name) = pass.output { written.insert(name) }
            switch pass {
            case .fused(let fused): check(fused, isLast: isLast)
            case .node(let node): check(node.node, isSampler: false)
            }
        }
        checkTextures(written: written)
        let overlays = passes.count { $0.overlay != nil }
        expect(overlays <= 1, .output, "\(overlays) overlay steps")
        expect(plan.writesOutput == (overlays > 0 && passes.count > 1), .writesOutput, "writesOutput \(plan.writesOutput)")
        expect(plan.output.color.isValid, .output, "output color \(plan.output.color)")
        // One side tone maps HDR: the compositor, or the graph, which encodes for the output.
        let graphToneMaps = plan.source.color.transfer.isHDR && plan.output.color.toneMapping == .none
        expect(light == (graphToneMaps ? .encoded : .signal), .light, "the target gets \(light) light")
    }

    /// Passes up to `sourcePass` handle planes: `planes` merges and nodes at the plane hooks, then the one `source`
    /// fetch; after it only nodes' bindings read decoded planes.
    private func checkStructure(_ pass: DisplayPass, index: Int, isLast: Bool, written: Set<DisplayTextureName>, sourcePass: Int) {
        if case .fused(let fused) = pass {
            switch fused.fetch {
            case .source, .sourceTextures: expect(index == sourcePass, .passes, "pass \(index) converts the source again")
            case .planes: expect(index < sourcePass, .passes, "pass \(index) merges planes after the source")
            case .texture, .sampler: expect(index > sourcePass, .passes, "pass \(index) reads a texture before the source")
            }
        }
        if case .node(let node) = pass, nodes.indices.contains(node.node.index), case .display(let hook) = nodes[node.node.index].descriptor.placement {
            expect((hook < .main) == (index < sourcePass), .passes, "node at \(hook) in pass \(index)")
        }
        expect((pass.output == .target) == isLast, .passes, "pass \(index) writes \(pass.output)")
        let decodedInput = pass.input?.decodedPlane != nil
        expect(!decodedInput || index < sourcePass, .passes, "pass \(index) reads a decoded plane as its input")
        for name in pass.reads where name.decodedPlane == nil && name != .output {
            expect(written.contains(name), .textures, "pass \(index) reads \(name) before a pass writes it")
        }
        if pass.input == .output {
            expect(plan.writesOutput, .textures, "pass \(index) reads OUTPUT, which no pass keeps")
        }
        if case .texture(let name) = pass.output {
            expect(!written.contains(name), .textures, "\(name) written twice")
            expect(plan.texture(name) != nil, .textures, "\(name) is not in the texture table")
        }
    }

    private func checkTextures(written: Set<DisplayTextureName>) {
        let names = plan.textures.map(\.name)
        expect(Set(names).count == names.count, .textures, "duplicate names \(names)")
        expect(!names.contains(.output), .textures, "OUTPUT in the texture table")
        expect(!names.contains { $0.decodedPlane != nil }, .textures, "a decoded plane in the texture table")
        expect(Set(names) == written, .textures, "table \(names), written \(written)")
    }

    private func check(_ node: DisplayStep.Node, isSampler: Bool) {
        guard nodes.indices.contains(node.index) else {
            expect(false, .nodes, "node \(node.index) of \(nodes.count)")
            return
        }
        let descriptor = nodes[node.index].descriptor
        expect(descriptor.id == node.id, .nodes, "node \(node.index) is \(descriptor.id), not \(node.id)")
        expect(descriptor.isSampler == node.isSampler && node.isSampler == isSampler, .nodes, "node \(node.id) as a sampler")
        expect(descriptor.readsInput == node.readsInput, .nodes, "node \(node.id) reading its input")
    }

    private func check(_ pass: FusedPass, isLast: Bool) {
        switch pass.fetch {
        case .source(let steps): check(steps, planes: nil)
        case .sourceTextures(let steps, let planes): check(steps, planes: planes)
        case .planes(let merge): check(merge, output: pass.output)
        case .texture: break
        case .sampler(let node, _): check(node, isSampler: true)
        }
        let transfer = plan.source.color.transfer
        if let value = pass.linearize {
            step("linearize", requires: .signal, leaves: .linear)
            expect(value.transfer == transfer, .light, "linearize from \(value.transfer)")
        }
        if let value = pass.sigmoidize {
            step("sigmoidize", requires: .linear, leaves: .sigmoid(value))
        }
        if let value = pass.unsigmoidize {
            step("unsigmoidize", requires: .sigmoid(value), leaves: .linear)
        }
        if let value = pass.delinearize {
            step("delinearize", requires: .linear, leaves: .signal)
            expect(value.transfer == transfer, .light, "delinearize to \(value.transfer)")
        }
        if let value = pass.toneMap {
            step("toneMap", requires: .linear, leaves: .linear)
            check(value)
        }
        if let value = pass.encode {
            step("encode", requires: .linear, leaves: .encoded)
            check(value)
        }
        if let value = pass.overlay {
            expect(light == .signal || light == .encoded, .light, "overlay over \(light) light")
            check(value)
        }
        if let value = pass.dither {
            expect(isLast, .dither, "dither into a texture")
            expect(value.bitDepth == plan.output.pixelFormat.fixedPointBitDepth, .dither, "dither to \(value.bitDepth) bits")
        }
    }

    /// A light step `name`: the picture must be in `before`, and is in `after` from then on.
    private func step(_ name: String, requires before: Light, leaves after: Light) {
        expect(light == before, .light, "\(name) over \(light) light")
        light = after
    }

    /// Its upsampling is the source's, without textures in place of the planes; with them, only where chroma is not at
    /// luma size.
    private func check(_ steps: FusedPass.SourceSteps, planes: FusedPass.SourcePlanes?) {
        let source = plan.source
        let subsampling = source.pixelFormat.chromaSubsampling.flatMap { $0 == .yuv444 ? nil : $0 }
        switch planes {
        case nil:
            expect(steps.chromaUpsample?.subsampling == subsampling, .sourceSteps, "chromaUpsample \(String(describing: steps.chromaUpsample))")
        case .native:
            expect(steps.chromaUpsample == nil, .sourceSteps, "chromaUpsample of NATIVE")
        case .separate(let luma, let chroma):
            check(planes: luma, chroma, upsample: steps.chromaUpsample)
        }
        expect(steps.yuvToRGB.bitDepth == source.pixelFormat.bitDepth, .sourceSteps, "yuvToRGB \(steps.yuvToRGB.bitDepth)-bit")
        if steps.yuvToRGB.matrix == .identity {
            let format = source.pixelFormat
            expect(format.chromaSubsampling == .yuv444 || format.colorModel == .rgb, .sourceSteps, "identity matrix for \(format)")
            expect(planes == nil, .sourceSteps, "textures in place of R'G'B' planes")
        } else {
            expect(source.pixelFormat.colorModel == .yCbCr, .sourceSteps, "\(steps.yuvToRGB.matrix) matrix for R'G'B'")
        }
        if let adjustment = steps.colorAdjust {
            expect(adjustment.transfer == source.color.transfer, .sourceSteps, "colorAdjust in \(adjustment.transfer)")
            expect(adjustment.gamma > 0, .sourceSteps, "colorAdjust gamma \(adjustment.gamma)")
        }
    }

    private func check(_ merge: PlaneMerge, output: PassOutput) {
        guard case .separate(let luma, let chroma) = merge.planes else {
            expect(false, .sourceSteps, "merge of NATIVE")
            return
        }
        if merge.output == .chroma {
            expect(plan.source.pixelFormat.planeLayout != .luma, .sourceSteps, "chroma merge of luma alone")
        }
        let size: PixelSize? = if case .texture(let name) = output { plan.texture(name)?.size } else { nil }
        check(planes: luma, chroma, upsample: merge.chromaUpsample, size: size)
    }

    /// Upsampling, the source's, only where chroma is not at `size`, the luma's or what a merge writes; a decoded luma
    /// is plane 0.
    private func check(planes luma: DisplayTextureName, _ chroma: DisplayTextureName?, upsample: DisplayStep.ChromaUpsample?, size: PixelSize? = nil) {
        let source = plan.source
        expect(luma.decodedPlane == nil || luma == .plane(0), .sourceSteps, "luma \(luma)")
        let target = size ?? (luma.decodedPlane == nil ? plan.texture(luma)?.size : source.size)
        let chromaSize = chroma.flatMap { plan.texture($0)?.size } ?? source.pixelFormat.chromaSubsampling?.chromaSize(for: source.size)
        if let upsample {
            expect(upsample.subsampling == source.pixelFormat.chromaSubsampling, .sourceSteps, "chromaUpsample \(upsample.subsampling)")
        }
        if let chromaSize, let target {
            expect((upsample != nil) == (chromaSize != target), .sourceSteps, "chromaUpsample \(String(describing: upsample)) of \(chromaSize) to \(target)")
        }
    }

    private func check(_ toneMap: DisplayStep.ToneMap) {
        expect((203...10_000).contains(toneMap.sourcePeak), .toneMap, "source peak \(toneMap.sourcePeak)")
        if let target = toneMap.targetPeak {
            expect(target > 0 && !plan.followsHeadroom, .toneMap, "target peak \(target)")
        } else {
            expect(plan.followsHeadroom, .toneMap, "a headroom target into a drawable that does not follow it")
        }
    }

    private func check(_ encoding: DisplayStep.Encoding) {
        let output = plan.output.color
        expect(encoding.sourcePrimaries.chromaticities != nil, .output, "encode from \(encoding.sourcePrimaries)")
        expect(encoding.primaries == output.primaries && output.primaries.chromaticities != nil, .output, "encode to \(encoding.primaries)")
        expect(encoding.curve.rawValue == output.transfer.rawValue, .output, "encode with \(encoding.curve)")
    }

    private func check(_ overlay: DisplayStep.Overlay) {
        let output = plan.output.color
        expect(output.primaries.chromaticities != nil, .output, "overlay to \(output.primaries)")
        let expected = DisplayStep.Overlay(output: output, hdrWhite: overlay.hdrWhite)
        expect(overlay == expected, .output, "overlay \(overlay) for \(expected)")
    }
}
