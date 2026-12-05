@_spi(Benchmark) @testable import FlowMetal
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Testing

/// GPU tests share the GPU and the process-wide `FlowMetrics` counters, which cannot be isolated, so they run serially.
@Suite(.serialized, .requiresMetal4)
enum Metal4Tests {}

struct ColorCase: CustomTestStringConvertible, Sendable {
    var format: VideoPixelFormat
    var range: ColorRange
    var matrix: MatrixCoefficients
    var output: DisplayPixelFormat

    var testDescription: String { "\(format) \(range) \(matrix) → \(output)" }
    var outputBits: Int { output.fixedPointBitDepth ?? 8 }
}

struct SitingCase: CustomTestStringConvertible, Sendable {
    var format: VideoPixelFormat
    var location: ChromaLocation
    var vertical: Bool
    var w7: Double
    var w8: Double

    init(_ format: VideoPixelFormat, _ location: ChromaLocation, vertical: Bool, w7: Double, w8: Double) {
        (self.format, self.location, self.vertical, self.w7, self.w8) = (format, location, vertical, w7, w8)
    }

    var testDescription: String { "\(format) \(location) \(vertical ? "vertical" : "horizontal")" }
}

extension Metal4Tests {
    @Suite("Y'CbCr → R'G'B'")
    struct ColorTests {
        static let cases: [ColorCase] = {
            var cases: [ColorCase] = []
            let formats: [(VideoPixelFormat, DisplayPixelFormat)] = [
                (.nv12, .bgra8Unorm), (.p010, .bgra8Unorm), (.p010, .rgb10a2Unorm), (.p010, .bgr10a2Unorm),
                (.nv16, .bgra8Unorm), (.p210, .bgr10a2Unorm), (.nv24, .bgra8Unorm), (.p410, .bgr10a2Unorm),
                (.yuv420p, .bgra8Unorm), (.yuv422p, .bgra8Unorm), (.yuv444p, .bgra8Unorm),
                (.yuv420p10, .bgra8Unorm), (.yuv420p10, .bgr10a2Unorm), (.yuv422p10, .bgr10a2Unorm), (.yuv444p10, .bgr10a2Unorm),
                (.yuv420p12, .bgr10a2Unorm), (.yuv422p12, .bgr10a2Unorm), (.yuv444p12, .bgr10a2Unorm),
                (.p216, .bgr10a2Unorm), (.p416, .bgr10a2Unorm),
            ]
            for (format, output) in formats {
                for range in ColorRange.allCases {
                    for matrix in [MatrixCoefficients.smpte170m, .bt709, .bt2020NCL] {
                        cases.append(ColorCase(format: format, range: range, matrix: matrix, output: output))
                    }
                }
            }
            return cases
        }()

        /// Black, white, and 75% color bars (yellow, cyan, green, magenta, red, blue).
        static let bars: [SIMD3<Double>] = [
            [0, 0, 0], [1, 1, 1], [0.75, 0.75, 0], [0, 0.75, 0.75], [0, 0.75, 0], [0.75, 0, 0.75], [0.75, 0, 0], [0, 0, 0.75],
        ]
        static let barWidth = 16

        @Test(arguments: cases)
        func colorBarsMatchReference(_ testCase: ColorCase) throws {
            let size = PixelSize(width: Self.bars.count * Self.barWidth, height: 16)
            let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: testCase.matrix, range: testCase.range, chromaLocation: .left)
            let bitDepth = testCase.format.bitDepth
            let codes = Self.bars.map {
                quantizedYCbCr($0, matrix: testCase.matrix, range: testCase.range, bitDepth: bitDepth)
            }
            let buffer = try makePixelBuffer(testCase.format, range: testCase.range, size: size) { x, _ in codes[x / Self.barWidth] }
            let harness = try Harness(makePlan(source: size, format: testCase.format, color: color, output: size, outputFormat: testCase.output))

            harness.renderAndWait(makeFrame(buffer, color: color))

            // ±1 LSB for 8-bit output, ±2 for 10-bit (float shader math vs double reference).
            let tolerance = testCase.outputBits == 8 ? 1 : 2
            for (index, code) in codes.enumerated() {
                let expected = expectedRGB(code, matrix: testCase.matrix, range: testCase.range, bitDepth: bitDepth, outputBits: testCase.outputBits)
                let actual = readPixel(harness.presenter, x: index * Self.barWidth + Self.barWidth / 2, y: size.height / 2)
                #expect(actual.isClose(to: expected, tolerance: tolerance), "bar \(index) code \(code): \(actual) ≠ \(expected)")
            }
        }

        /// Luma only: every code is a gray of neutral chroma, whatever the matrix.
        @Test(arguments: [VideoPixelFormat.gray, .gray10, .gray10le, .gray12le], ColorRange.allCases)
        func lumaIsGray(format: VideoPixelFormat, range: ColorRange) throws {
            let bitDepth = format.bitDepth
            let shift = bitDepth - 8
            let half = 128 << shift
            let codes = [0, 16, 64, 128, 180, 235, 255].map { $0 << shift }
            let size = PixelSize(width: codes.count * Self.barWidth, height: 16)
            let output: DisplayPixelFormat = bitDepth > 8 ? .bgr10a2Unorm : .bgra8Unorm
            let outputBits = bitDepth > 8 ? 10 : 8
            let buffer = try makePixelBuffer(format, range: range, size: size) { x, _ in
                YCbCr(y: codes[x / Self.barWidth], cb: 0, cr: 0)
            }
            for matrix in [MatrixCoefficients.smpte170m, .bt709, .bt2020NCL] {
                let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: matrix, range: range, chromaLocation: .left)
                let harness = try Harness(makePlan(source: size, format: format, color: color, output: size, outputFormat: output))
                #expect(harness.pipeline.program.planes == .luma)

                harness.renderAndWait(makeFrame(buffer, color: color))

                for (index, code) in codes.enumerated() {
                    let expected = expectedRGB(YCbCr(y: code, cb: half, cr: half), matrix: matrix, range: range, bitDepth: bitDepth, outputBits: outputBits)
                    let actual = readPixel(harness.presenter, x: index * Self.barWidth + Self.barWidth / 2, y: size.height / 2)
                    #expect(actual.red == actual.green && actual.green == actual.blue, "code \(code) \(matrix): \(actual) is not gray")
                    #expect(actual.isClose(to: expected, tolerance: outputBits == 8 ? 1 : 2), "code \(code) \(matrix): \(actual) ≠ \(expected)")
                }
            }
        }

        /// The identity matrix: G, B, R in the Y', Cb, Cr samples, each quantized at luma's range (H.273); RGB layouts
        /// hold them in those planes.
        @Test(arguments: [VideoPixelFormat.nv24, .p410, .yuv444p, .yuv444p10, .gbrp, .gbrp10, .gbrp12], ColorRange.allCases)
        func identityReadsGBR(format: VideoPixelFormat, range: ColorRange) throws {
            let size = PixelSize(width: Self.bars.count * Self.barWidth, height: 16)
            let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .identity, range: range, chromaLocation: .left)
            let bitDepth = format.bitDepth
            let steps = Double(1 << (bitDepth - 8))
            let maxCode = Double((1 << bitDepth) - 1)
            func code(_ value: Double) -> Int { Int((range == .full ? value * maxCode : steps * (16 + 219 * value)).rounded()) }
            let codes = Self.bars.map { YCbCr(y: code($0.y), cb: code($0.z), cr: code($0.x)) }
            let outputBits = bitDepth > 8 ? 10 : 8
            let output: DisplayPixelFormat = bitDepth > 8 ? .bgr10a2Unorm : .bgra8Unorm
            let buffer = try makePixelBuffer(format, range: range, size: size) { x, _ in codes[x / Self.barWidth] }
            let harness = try Harness(makePlan(source: size, format: format, color: color, output: size, outputFormat: output))
            #expect(harness.pipeline.program.matrix == .identity)

            harness.renderAndWait(makeFrame(buffer, color: color))

            let outputMax = Double((1 << outputBits) - 1)
            for (index, bar) in Self.bars.enumerated() {
                let expected = RGB(
                    red: Int((bar.x * outputMax).rounded()), green: Int((bar.y * outputMax).rounded()), blue: Int((bar.z * outputMax).rounded())
                )
                let actual = readPixel(harness.presenter, x: index * Self.barWidth + Self.barWidth / 2, y: size.height / 2)
                #expect(actual.isClose(to: expected, tolerance: outputBits == 8 ? 1 : 2), "bar \(index): \(actual) ≠ \(expected)")
            }
        }

        /// Chroma steps from gray to red at chroma texel c with c · factor ≥ 8, so always between luma columns or rows 7 | 8;
        /// `w7`, `w8` are the red weights at luma pixels 7 and 8. For 4:2:0 at pixel 7 (center 7.5) the sampled chroma
        /// position is 7.5 / 2 + offset: co-sited (offset 0.25) lands midway between texels 3 and 4; centered (offset 0)
        /// a quarter of the way. Pixel 8 catches a vertical factor of 2 applied to 4:2:2.
        @Test(arguments: [
            SitingCase(.nv12, .left, vertical: false, w7: 0.5, w8: 1),
            SitingCase(.nv12, .center, vertical: false, w7: 0.25, w8: 0.75),
            SitingCase(.nv12, .topLeft, vertical: true, w7: 0.5, w8: 1),
            SitingCase(.nv12, .left, vertical: true, w7: 0.25, w8: 0.75),
            SitingCase(.nv12, .bottomLeft, vertical: true, w7: 0, w8: 0.5),
            SitingCase(.nv16, .left, vertical: false, w7: 0.5, w8: 1),
            SitingCase(.nv16, .center, vertical: false, w7: 0.25, w8: 0.75),
            SitingCase(.nv16, .topLeft, vertical: true, w7: 0, w8: 1),
            SitingCase(.nv16, .bottomLeft, vertical: true, w7: 0, w8: 1),
            SitingCase(.nv24, .left, vertical: false, w7: 0, w8: 1),
            SitingCase(.nv24, .topLeft, vertical: true, w7: 0, w8: 1),
            // Separate Cb and Cr planes sample at the same positions as interleaved ones.
            SitingCase(.yuv420p, .left, vertical: false, w7: 0.5, w8: 1),
            SitingCase(.yuv420p, .topLeft, vertical: true, w7: 0.5, w8: 1),
            SitingCase(.yuv422p, .center, vertical: false, w7: 0.25, w8: 0.75),
            SitingCase(.yuv444p, .left, vertical: false, w7: 0, w8: 1),
        ])
        func chromaSitingShiftsSampling(_ testCase: SitingCase) throws {
            let size = PixelSize(width: 16, height: 16)
            let format = testCase.format
            let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full, chromaLocation: testCase.location)
            let subsampling = try #require(format.chromaSubsampling)
            let factor = testCase.vertical ? subsampling.verticalFactor : subsampling.horizontalFactor
            let gray = YCbCr(y: 128, cb: 128, cr: 128)
            let red = YCbCr(y: 128, cb: 64, cr: 224)
            let buffer = try makePixelBuffer(format, range: .full, size: size) { x, y in
                (testCase.vertical ? y : x) / factor * factor >= 8 ? red : gray
            }
            let harness = try Harness(makePlan(source: size, format: format, color: color, output: size))

            harness.renderAndWait(makeFrame(buffer, color: color))

            for (index, weight) in [(7, testCase.w7), (8, testCase.w8)] {
                func mix(_ a: Int, _ b: Int) -> Double { Double(a) * (1 - weight) + Double(b) * weight }
                let expected = expectedRGB(
                    y: 128, cb: mix(gray.cb, red.cb), cr: mix(gray.cr, red.cr), matrix: .bt709, range: .full, bitDepth: 8, outputBits: 8
                )
                let actual = testCase.vertical ? readPixel(harness.presenter, x: 8, y: index) : readPixel(harness.presenter, x: index, y: 8)
                #expect(actual.isClose(to: expected, tolerance: 1), "pixel \(index): \(actual) ≠ \(expected)")
            }
        }

        @Test("Black and white hit the output extremes")
        func blackAndWhiteAreExact() throws {
            let size = PixelSize(width: 32, height: 16)
            let color = ColorInfo.bt709
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: size) { x, _ in
                x < 16 ? YCbCr(y: 16, cb: 128, cr: 128) : YCbCr(y: 235, cb: 128, cr: 128)
            }
            let harness = try Harness(makePlan(source: size, format: .nv12, color: color, output: size))
            harness.renderAndWait(makeFrame(buffer, color: color))
            #expect(readPixel(harness.presenter, x: 4, y: 8) == RGB(red: 0, green: 0, blue: 0))
            #expect(readPixel(harness.presenter, x: 28, y: 8) == RGB(red: 255, green: 255, blue: 255))
        }
    }
}
