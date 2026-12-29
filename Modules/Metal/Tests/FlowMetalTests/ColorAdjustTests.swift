@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Foundation
import Testing

/// Color adjustment in double precision (docs/architecture/rendering.md#built-in-steps).
enum AdjustReference {
    /// mpv's order: saturation around the matrix's luma, contrast, brightness, gamma.
    static func adjust(_ rgb: SIMD3<Double>, matrix: MatrixCoefficients, _ value: DisplayStep.ColorAdjust) -> SIMD3<Double> {
        let (kr, kb) = lumaWeights(matrix)
        let luma = kr * rgb.x + (1 - kr - kb) * rgb.y + kb * rgb.z
        let adjusted = (luma + value.saturation * (rgb - luma)) * value.contrast + value.brightness
        return SIMD3(pow(max(adjusted.x, 0), 1 / value.gamma), pow(max(adjusted.y, 0), 1 / value.gamma), pow(max(adjusted.z, 0), 1 / value.gamma))
    }

    /// An HDR gray signal: adjusted in display light over SDR white (203 cd/m²) encoded with a 1/2.4 power.
    static func adjustGray(_ signal: Double, transfer: TransferCharacteristics, _ value: DisplayStep.ColorAdjust) -> Double {
        let white = 203.0 / 10_000
        let hlg = transfer == .aribStdB67
        let linear = hlg ? ToneMapReference.hlgToLinear(signal) : ToneMapReference.pqToLinear(signal)
        let encoded = pow(linear / white, 1 / 2.4)
        let adjusted = adjust(SIMD3(repeating: encoded), matrix: .bt2020NCL, value).x
        let result = pow(adjusted, 2.4) * white
        return hlg ? hlgSignal(result) : PerceptualQuantizer.signal(nits: result * 10_000)
    }

    /// Inverse of `ToneMapReference.hlgToLinear` for a gray.
    static func hlgSignal(_ display: Double) -> Double {
        let (scale, offset, center) = (0.17883277, 0.28466892, 0.55991073)
        let scene = pow(display * 10, 1 / 1.2)
        return scene <= 1.0 / 12 ? (3 * scene).squareRoot() : scale * log(12 * scene - offset) + center
    }
}

/// `plan` with `adjustment` after its `yuvToRGB`, as `FlowGraph` compiles it.
func adjusted(_ plan: DisplayPlan, _ adjustment: DisplayStep.ColorAdjust) -> DisplayPlan {
    var plan = plan
    plan.edit { pass in
        guard case .source(var steps) = pass.fetch else { preconditionFailure("The first pass reads the source") }
        steps.colorAdjust = adjustment
        pass.fetch = .source(steps)
    }
    return plan
}

struct ColorAdjustProgramTests {
    static let size = PixelSize(width: 16, height: 16)

    @Test func parametersAndPipeline() throws {
        let adjustment = DisplayStep.ColorAdjust(transfer: .bt709, saturation: 1.3, contrast: 0.8, brightness: 0.1, gamma: 2)
        let program = try DisplayProgram(adjusted(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size), adjustment))
        #expect(program.adjust == .sdr)
        #expect(program.variant.adjust == .sdr)
        #expect(!KernelVariant.prewarmed.contains(program.variant), "Compiled on first use")
        #expect(program.adjustParameters == SIMD4(1.3, 0.8, 0.1, 0.5))
        let uniforms = program.uniforms(luma: Self.size, chroma: PixelSize(width: 8, height: 8))
        #expect(uniforms.adjust == program.adjustParameters)
    }

    @Test(arguments: [(TransferCharacteristics.smpte2084, KernelTransfer.pq), (.aribStdB67, .hlg)])
    func hdrAdjustsInDisplayLight(transfer: TransferCharacteristics, expected: KernelTransfer) throws {
        let color = ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .limited)
        let adjustment = DisplayStep.ColorAdjust(transfer: transfer, saturation: 1, contrast: 1.1, brightness: 0, gamma: 1)
        let program = try DisplayProgram(adjusted(makePlan(source: Self.size, format: .p010, color: color, output: Self.size), adjustment))
        #expect(program.adjust == expected)
    }

    @Test func neutralPlansKeepThePrewarmedPipeline() throws {
        let program = try DisplayProgram(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size))
        #expect(program.adjust == .none)
        #expect(program.adjustParameters == .zero)
        #expect(KernelVariant.prewarmed.contains(program.variant))
    }
}

struct AdjustCase: CustomTestStringConvertible, Sendable {
    var saturation = 1.0
    var contrast = 1.0
    var brightness = 0.0
    var gamma = 1.0

    var testDescription: String { "s \(saturation) c \(contrast) b \(brightness) γ \(gamma)" }

    func operation(_ transfer: TransferCharacteristics) -> DisplayStep.ColorAdjust {
        .init(transfer: transfer, saturation: saturation, contrast: contrast, brightness: brightness, gamma: gamma)
    }
}

extension Metal4Tests {
    @Suite("Color adjustment")
    struct ColorAdjustTests {
        /// Each adjustment alone, at mpv's limits where they stay visible, then all together.
        static let cases = [
            AdjustCase(saturation: 0), AdjustCase(saturation: 2), AdjustCase(contrast: 0.5), AdjustCase(contrast: 1.5),
            AdjustCase(brightness: -0.2), AdjustCase(brightness: 0.2), AdjustCase(gamma: 0.125), AdjustCase(gamma: 8),
            AdjustCase(saturation: 1.3, contrast: 0.8, brightness: 0.1, gamma: 2.8284271247461903),
        ]

        @Test("SDR color bars match the reference", arguments: cases)
        func barsMatchReference(_ testCase: AdjustCase) throws {
            let bars = ColorTests.bars
            let width = ColorTests.barWidth
            let size = PixelSize(width: bars.count * width, height: 8)
            let codes = bars.map { quantizedYCbCr($0, matrix: .bt709, range: .limited, bitDepth: 8) }
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: size) { x, _ in codes[x / width] }
            let adjustment = testCase.operation(.bt709)
            let harness = try Harness(adjusted(makePlan(source: size, format: .nv12, color: .bt709, output: size), adjustment))

            harness.renderAndWait(makeFrame(buffer, color: .bt709))

            #expect(harness.pipeline.lastEncodedPassCount == 1)
            for (index, code) in codes.enumerated() {
                let rgb = AdjustReference.adjust(decoded(code), matrix: .bt709, adjustment)
                let expected = RGB(red: quantize(rgb.x), green: quantize(rgb.y), blue: quantize(rgb.z))
                let actual = readPixel(harness.presenter, x: index * width + width / 2, y: 4)
                #expect(actual.isClose(to: expected, tolerance: 1), "bar \(index): \(actual) ≠ \(expected)")
            }
        }

        /// PQ grays near black, at SDR white, and at 1000 cd/m²; HLG at 50%, 75% (white), 90%.
        @Test("HDR grays match the reference", arguments: [
            (TransferCharacteristics.smpte2084, [300, 594, 769]), (.aribStdB67, [512, 767, 921]),
        ])
        func hdrGraysMatchReference(transfer: TransferCharacteristics, codes: [Int]) throws {
            let color = ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft)
            let size = PixelSize(width: codes.count * 16, height: 8)
            let buffer = try makePixelBuffer(.p010, range: .full, size: size) { x, _ in YCbCr(y: codes[x / 16], cb: 512, cr: 512) }
            for testCase in [AdjustCase(contrast: 1.2), AdjustCase(brightness: 0.1), AdjustCase(gamma: 2)] {
                let adjustment = testCase.operation(transfer)
                let plan = makePlan(source: size, format: .p010, color: color, output: size, outputFormat: .rgb10a2Unorm)
                let harness = try Harness(adjusted(plan, adjustment))

                harness.renderAndWait(makeFrame(buffer, color: color))

                for (index, code) in codes.enumerated() {
                    let signal = AdjustReference.adjustGray(Double(code) / 1023, transfer: transfer, adjustment)
                    let expected = Int((min(max(signal, 0), 1) * 1023).rounded())
                    let actual = readPixel(harness.presenter, x: index * 16 + 8, y: 4)
                    #expect(actual.isClose(to: RGB(red: expected, green: expected, blue: expected), tolerance: 2),
                            "\(testCase.testDescription) code \(code): \(actual) ≠ \(expected)")
                }
            }
        }

        /// Neutral values (which `FlowGraph` omits) through display light and back keep colors: the inverse OOTF and OETF
        /// undo HLG's luminance-dependent OOTF.
        @Test("HDR colors survive the round trip through display light", arguments: [TransferCharacteristics.smpte2084, .aribStdB67])
        func hdrRoundTrip(transfer: TransferCharacteristics) throws {
            let color = ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
            let bars = ColorTests.bars.dropFirst()
            let size = PixelSize(width: bars.count * 16, height: 8)
            let codes = bars.map { quantizedYCbCr($0, matrix: .bt2020NCL, range: .limited, bitDepth: 10) }
            let buffer = try makePixelBuffer(.p010, range: .limited, size: size) { x, _ in codes[x / 16] }
            let plan = makePlan(source: size, format: .p010, color: color, output: size, outputFormat: .rgb10a2Unorm)
            let plain = try Harness(plan)
            let roundTrip = try Harness(adjusted(plan, AdjustCase().operation(transfer)))

            plain.renderAndWait(makeFrame(buffer, color: color))
            roundTrip.renderAndWait(makeFrame(buffer, color: color))

            for index in codes.indices {
                let expected = readPixel(plain.presenter, x: index * 16 + 8, y: 4)
                let actual = readPixel(roundTrip.presenter, x: index * 16 + 8, y: 4)
                #expect(actual.isClose(to: expected, tolerance: 1), "bar \(index): \(actual) ≠ \(expected)")
            }
        }

        /// PQ at 1000 cd/m², gray and saturated, against `ColorAdjust.peak(after:)`: never above it, and the gray reaches
        /// it unless saturation could lift a color past the gray.
        @Test("Adjusted PQ stays within the peak the compositor is told", arguments: cases)
        func pqStaysWithinPeak(_ testCase: AdjustCase) throws {
            let color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .full, chromaLocation: .topLeft)
            let top = PerceptualQuantizer.signal(nits: 1000)
            let colors: [SIMD3<Double>] = [[1, 1, 1], [1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 0], [0, 1, 1], [1, 0, 1], [1, 0.5, 0]]
            let size = PixelSize(width: colors.count * 16, height: 8)
            let codes = colors.map { quantizedYCbCr($0 * top, matrix: .bt2020NCL, range: .full, bitDepth: 10) }
            let buffer = try makePixelBuffer(.p010, range: .full, size: size) { x, _ in codes[x / 16] }
            let plan = makePlan(source: size, format: .p010, color: color, output: size, outputFormat: .rgb10a2Unorm)
            let plain = try Harness(plan)
            let adjustment = testCase.operation(.smpte2084)
            let harness = try Harness(adjusted(plan, adjustment))

            plain.renderAndWait(makeFrame(buffer, color: color))
            harness.renderAndWait(makeFrame(buffer, color: color))

            func largest(_ presenter: OffscreenPresenter) -> Int {
                colors.indices.map { index in
                    let pixel = readPixel(presenter, x: index * 16 + 8, y: 4)
                    return max(pixel.red, pixel.green, pixel.blue)
                }.max() ?? 0
            }
            let peak = ToneMapReference.pqToLinear(Double(largest(plain.presenter)) / 1023) * 10_000
            let bound = min(adjustment.peak(after: peak), 10_000)
            let boundCode = Int((PerceptualQuantizer.signal(nits: bound) * 1023).rounded())
            let actual = largest(harness.presenter)
            #expect(actual <= boundCode + 1, "\(actual) above \(boundCode) (\(bound) cd/m²)")
            if testCase.saturation <= 1 {
                #expect(actual >= boundCode - 2, "\(actual) well below \(boundCode) (\(bound) cd/m²)")
            }
        }

        @Test("In HDR, reference white moves as SDR white does")
        func hdrWhiteMatchesSDR() {
            // Contrast 1.2 on SDR white gives 1.2 in R'G'B'; PQ white (594, 203 cd/m²) should become 203 · 1.2^2.4.
            let signal = AdjustReference.adjustGray(594.0 / 1023, transfer: .smpte2084, AdjustCase(contrast: 1.2).operation(.smpte2084))
            let nits = ToneMapReference.pqToLinear(signal) * 10_000
            let white = ToneMapReference.pqToLinear(594.0 / 1023) * 10_000
            #expect(abs(nits / white - pow(1.2, 2.4)) < 0.01)
        }

        /// 8-bit limited Y'CbCr → R'G'B' in double precision.
        private func decoded(_ code: YCbCr) -> SIMD3<Double> {
            let (kr, kb) = lumaWeights(.bt709)
            let y = (Double(code.y) - 16) / 219
            let cb = (Double(code.cb) - 128) / 224
            let cr = (Double(code.cr) - 128) / 224
            let green = y - (2 * kb * (1 - kb) / (1 - kr - kb)) * cb - (2 * kr * (1 - kr) / (1 - kr - kb)) * cr
            return SIMD3(y + (2 - 2 * kr) * cr, green, y + (2 - 2 * kb) * cb)
        }

        private func quantize(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
    }
}
