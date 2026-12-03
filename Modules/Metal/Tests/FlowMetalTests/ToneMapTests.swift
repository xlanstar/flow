@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Foundation
import IOSurface
import Testing

/// BT.2390 in double precision, for neutral grays (max(R, G, B) is every channel).
enum ToneMapReference {
    static func pqToLinear(_ signal: Double) -> Double {
        let (m1, m2, c1, c2, c3) = (0.1593017578125, 78.84375, 0.8359375, 18.8515625, 18.6875)
        let power = pow(min(max(signal, 0), 1), 1 / m2)
        return pow(max(power - c1, 0) / (c2 - c3 * power), 1 / m1)
    }

    /// HLG signal → display light for a 1000 cd/m² display; 1 = 10000 cd/m².
    static func hlgToLinear(_ signal: Double) -> Double {
        let (scale, offset, center) = (0.17883277, 0.28466892, 0.55991073)
        let scene = signal <= 0.5 ? signal * signal / 3 : (exp((signal - center) / scale) + offset) / 12
        return 0.1 * pow(scene, 1.2)
    }

    /// Display light `linear` (1 = 10000 cd/m²) mapped from `sourcePeak` to `targetPeak`, in cd/m².
    static func eetf(_ linear: Double, sourcePeak: Double, targetPeak: Double) -> Double {
        let source = PerceptualQuantizer.signal(nits: sourcePeak)
        let maxLuminance = min(PerceptualQuantizer.signal(nits: targetPeak) / source, 1)
        let ks = 1.5 * maxLuminance - 0.5
        let e1 = min(PerceptualQuantizer.signal(nits: linear * 10_000) / source, 1)
        var e2 = e1
        if e1 > ks {
            let knee = (e1 - ks) / (1 - ks)
            let (k2, k3) = (knee * knee, knee * knee * knee)
            e2 = (2 * k3 - 3 * k2 + 1) * ks + (k3 - 2 * k2 + knee) * (1 - ks) + (-2 * k3 + 3 * k2) * maxLuminance
        }
        return e1 > ks ? pqToLinear(e2 * source) * 10_000 : linear * 10_000
    }

    /// sRGB-encoded SDR value in [0, 1].
    static func sdr(_ linear: Double, sourcePeak: Double, targetPeak: Double = 203) -> Double {
        let value = min(max(eetf(linear, sourcePeak: sourcePeak, targetPeak: targetPeak) / targetPeak, 0), 1)
        return value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055
    }
}

/// `plan` with HDR tone mapped by the graph, as `FlowGraph` compiles it: to SDR white with the sRGB curve, or with
/// `targetPeak` `nil` to the headroom in extended linear Display P3.
func toneMapped(_ plan: DisplayPlan, sourcePeak: Double, targetPeak: Double? = 203) -> DisplayPlan {
    var plan = plan
    let color = plan.source.color
    let output = targetPeak == nil
        ? OutputColor(primaries: .smpte432, transfer: .linear, dynamicRange: .extended)
        : OutputColor(primaries: color.primaries, transfer: .srgb)
    plan.edit { pass in
        pass.linearize = .init(transfer: color.transfer)
        pass.toneMap = .init(sourcePeak: sourcePeak, targetPeak: targetPeak)
        pass.encode = .init(sourcePrimaries: color.primaries, primaries: output.primaries, curve: targetPeak == nil ? .linear : .srgb)
    }
    plan.output.color = output
    if targetPeak == nil { plan.output.pixelFormat = .rgba16Float }
    return plan
}

struct ToneMapProgramTests {
    static let size = PixelSize(width: 64, height: 36)
    static let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft)

    @Test func parametersFollowBT2390() throws {
        let program = try DisplayProgram(toneMapped(makePlan(source: Self.size, format: .p010, color: Self.pq, output: Self.size), sourcePeak: 1000))
        #expect(program.toneMap)
        #expect(program.variant.toneMap)
        #expect(program.variant.encode == .sdr)
        let parameters = program.toneMapParameters
        #expect(abs(parameters.x - 0.7518) < 0.0005, "PQ of 1000 cd/m²")
        #expect(abs(parameters.y - 0.5806 / 0.7518) < 0.0005, "PQ of 203 cd/m² over it")
        #expect(abs(parameters.z - (1.5 * parameters.y - 0.5)) < 1e-6)
        let uniforms = program.uniforms(luma: Self.size, chroma: PixelSize(width: 32, height: 18), headroom: 8)
        #expect(uniforms.toneMap == parameters, "A fixed target ignores the headroom")
        #expect(uniforms.toOutputR == SIMD4(1, 0, 0, 0), "Same primaries")
    }

    @Test("To the headroom: parameters per frame, BT.2020 to Display P3")
    func parametersFollowTheHeadroom() throws {
        let plan = toneMapped(makePlan(source: Self.size, format: .p010, color: Self.pq, output: Self.size), sourcePeak: 1000, targetPeak: nil)
        let program = try DisplayProgram(plan)
        #expect(program.variant.encode == .linear)
        let chroma = PixelSize(width: 32, height: 18)
        let sdr = program.uniforms(luma: Self.size, chroma: chroma, headroom: 1).toneMap
        let edr = program.uniforms(luma: Self.size, chroma: chroma, headroom: 4).toneMap
        #expect(abs(sdr.y - 0.5806 / 0.7518) < 0.0005, "Headroom 1 is SDR white")
        #expect(abs(Double(edr.y) - PerceptualQuantizer.signal(nits: 812) / PerceptualQuantizer.signal(nits: 1000)) < 0.0005, "4 × 203 cd/m²")
        #expect(program.uniforms(luma: Self.size, chroma: chroma, headroom: 8).toneMap.y == 1, "Above the source peak: as is")
        let uniforms = program.uniforms(luma: Self.size, chroma: chroma)
        // BT.2020 red is outside Display P3: its P3 red exceeds 1 and green goes negative.
        #expect(uniforms.toOutputR.x > 1 && uniforms.toOutputG.x < 0)
        #expect(abs(uniforms.toOutputR.x + uniforms.toOutputR.y + uniforms.toOutputR.z - 1) < 1e-5, "White stays white")
    }

    @Test func plansWithoutToneMappingKeepTheMinimalPipeline() throws {
        let program = try DisplayProgram(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size))
        #expect(!program.toneMap)
        #expect(program.toneMapParameters == .zero)
        #expect(KernelVariant.prewarmed.contains(program.variant))
    }
}

struct ToneMapCase: CustomTestStringConvertible, Sendable {
    var transfer: TransferCharacteristics
    /// Full-range 10-bit luma code of a neutral gray.
    var code: Int
    var sourcePeak: Double

    var testDescription: String { "\(transfer) code \(code) peak \(Int(sourcePeak))" }

    var expected: Int {
        let signal = Double(code) / 1023
        let linear = transfer == .aribStdB67 ? ToneMapReference.hlgToLinear(signal) : ToneMapReference.pqToLinear(signal)
        return Int((ToneMapReference.sdr(linear, sourcePeak: sourcePeak) * 255).rounded())
    }
}

extension Metal4Tests {
    @Suite("HDR → SDR")
    struct ToneMapTests {
        /// PQ codes: 0, ~55 cd/m² (below the knee, kept), ~203, ~1000 (the peak, to SDR white), ~4000 (clipped); HLG
        /// codes: 50%, 75% (reference white), 100%.
        static let cases = [0, 459, 594, 769, 924].map { ToneMapCase(transfer: .smpte2084, code: $0, sourcePeak: 1000) }
            + [ToneMapCase(transfer: .smpte2084, code: 769, sourcePeak: 4000)]
            + [512, 767, 1023].map { ToneMapCase(transfer: .aribStdB67, code: $0, sourcePeak: 1000) }

        @Test(arguments: cases)
        func grayMatchesReference(_ testCase: ToneMapCase) throws {
            let size = PixelSize(width: 16, height: 16)
            var color = ToneMapProgramTests.pq
            color.transfer = testCase.transfer
            let buffer = try makePixelBuffer(.p010, range: .full, size: size) { _, _ in YCbCr(y: testCase.code, cb: 512, cr: 512) }
            let plan = toneMapped(makePlan(source: size, format: .p010, color: color, output: size), sourcePeak: testCase.sourcePeak)
            let harness = try Harness(plan)

            harness.renderAndWait(makeFrame(buffer, color: color))

            let actual = readPixel(harness.presenter, x: 8, y: 8)
            let expected = RGB(red: testCase.expected, green: testCase.expected, blue: testCase.expected)
            #expect(actual.isClose(to: expected, tolerance: 1), "\(actual) ≠ \(expected)")
        }

        /// PQ codes as above on a display at `headroom`, in extended linear Display P3 (1 = SDR white).
        @Test(arguments: [(769, 1.0), (769, 2.0), (769, 4.0), (769, 8.0), (594, 2.0), (924, 4.0)])
        func headroomMatchesReference(code: Int, headroom: Double) throws {
            let size = PixelSize(width: 16, height: 16)
            let color = ToneMapProgramTests.pq
            let buffer = try makePixelBuffer(.p010, range: .full, size: size) { _, _ in YCbCr(y: code, cb: 512, cr: 512) }
            let plan = toneMapped(makePlan(source: size, format: .p010, color: color, output: size), sourcePeak: 1000, targetPeak: nil)
            let harness = try Harness(plan)

            harness.renderAndWait(makeFrame(buffer, color: color), headroom: headroom)

            let light = ToneMapReference.pqToLinear(Double(code) / 1023)
            let expected = Float(ToneMapReference.eetf(light, sourcePeak: 1000, targetPeak: 203 * headroom) / 203)
            let actual = readLinearPixel(harness.presenter, x: 8, y: 8)
            // Half floats hold about 3 decimal digits.
            #expect(abs(actual.x - expected) <= expected * 0.004 + 0.001, "\(actual) ≠ \(expected)")
            #expect(abs(actual.x - actual.y) < 0.002 && abs(actual.x - actual.z) < 0.002, "Gray stays gray in Display P3")
        }

        @Test("The source peak becomes SDR white; brighter light clips")
        func peakIsWhite() {
            #expect(ToneMapCase(transfer: .smpte2084, code: 769, sourcePeak: 1000).expected == 255)
            #expect(ToneMapCase(transfer: .smpte2084, code: 924, sourcePeak: 1000).expected == 255)
            #expect(ToneMapCase(transfer: .aribStdB67, code: 1023, sourcePeak: 1000).expected == 255)
            // Below the knee light is kept: code 459 is 54.6 cd/m², 0.269 of SDR white, sRGB 142.
            #expect(ToneMapCase(transfer: .smpte2084, code: 459, sourcePeak: 1000).expected == 142)
        }
    }
}

extension Metal4Tests {
    @Suite("Images (thumbnails)")
    struct ImageRendererTests {
        @Test("Draws a new tagged IOSurface per frame, outside the playback counters")
        func drawsTaggedSurfaces() throws {
            let source = PixelSize(width: 64, height: 36)
            let output = PixelSize(width: 32, height: 18)
            let color = ColorInfo.bt709
            let gray = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in YCbCr(y: 126, cb: 128, cr: 128) }
            let renderer = try Metal4DisplayRuntime(context: requireContext()).makeImageRenderer()
            let plan = makePlan(source: source, format: .nv12, color: color, output: output)
            let before = FlowMetrics.snapshot()

            let first = try renderer.render(makeFrame(gray, color: color), plan: plan)
            let second = try renderer.render(makeFrame(gray, color: color), plan: plan)

            #expect(FlowMetrics.snapshot() - before == .zero, "Thumbnails are not playback")
            #expect(first.contents !== second.contents, "Each image is its own surface")
            #expect(first.size == output)
            let surface = try #require(first.contents as? IOSurface)
            #expect(surface.width == 32 && surface.height == 18)
            #expect(surface.pixelFormat == kCVPixelFormatType_32BGRA)
            #expect(first.byteCount == surface.allocationSize)
            #expect(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) != nil, "Tagged for the compositor")
            surface.lock(options: .readOnly, seed: nil)
            defer { surface.unlock(options: .readOnly, seed: nil) }
            let word = surface.baseAddress.load(fromByteOffset: 9 * surface.bytesPerRow + 16 * 4, as: UInt32.self)
            let pixel = RGB(red: Int((word >> 16) & 0xFF), green: Int((word >> 8) & 0xFF), blue: Int(word & 0xFF))
            #expect(pixel.isClose(to: RGB(red: 128, green: 128, blue: 128), tolerance: 1))
        }

        // Catches a reused command buffer only under shader validation (scripts/test.sh), which then crashes.
        @Test("Draws again once an earlier plan's pass memory is freed")
        func drawsAfterPassMemoryIsFreed() throws {
            let output = PixelSize(width: 32, height: 18)
            let renderer = try Metal4DisplayRuntime(context: requireContext()).makeImageRenderer()
            // The larger source needs a larger heap, so the plan after each frees the one before.
            for source in [PixelSize(width: 64, height: 64), PixelSize(width: 128, height: 128), PixelSize(width: 64, height: 64)] {
                let plan = MultiPassPlans.main(makePlan(source: source, format: .nv12, color: .bt709, output: output), nodes: 0)
                let gray = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in YCbCr(y: 126, cb: 128, cr: 128) }
                #expect(try renderer.render(makeFrame(gray, color: .bt709), plan: plan).size == output)
            }
        }

        @Test("Rejects a frame whose layout is not the plan's")
        func rejectsOtherLayouts() throws {
            let size = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.p010, range: .limited, size: size) { _, _ in YCbCr(y: 64, cb: 512, cr: 512) }
            let renderer = try Metal4DisplayRuntime(context: requireContext()).makeImageRenderer()
            #expect(throws: MetalError.self) {
                try renderer.render(makeFrame(buffer, color: .bt709), plan: makePlan(source: size, format: .nv12, color: .bt709, output: size))
            }
        }
    }
}
