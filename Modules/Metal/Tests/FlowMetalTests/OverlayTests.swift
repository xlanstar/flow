@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Foundation
import Testing

/// `plan` with the overlay step last, as `FlowGraph` compiles it with overlays attached.
func overlaid(_ plan: DisplayPlan) -> DisplayPlan {
    var plan = plan
    let overlay = DisplayStep.Overlay(output: plan.output.color)
    plan.edit { $0.overlay = overlay }
    return plan
}

/// IOSurface-backed premultiplied BGRA, `pixel` giving (red, green, blue, alpha) at each position.
func makeOverlayImage(size: PixelSize, pixel: (Int, Int) -> SIMD4<UInt8>) throws -> CVPixelBuffer {
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, size.width, size.height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw TestError.pixelBuffer(status) }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    // swiftlint:disable:next force_unwrapping - A locked buffer always has a base address.
    let base = CVPixelBufferGetBaseAddress(buffer)!
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    for y in 0..<size.height {
        for x in 0..<size.width {
            let value = pixel(x, y)
            base.storeBytes(of: SIMD4(value.z, value.y, value.x, value.w), toByteOffset: y * stride + x * 4, as: SIMD4<UInt8>.self)
        }
    }
    return buffer
}

struct OverlayProgramTests {
    static let size = PixelSize(width: 32, height: 16)
    static let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
    static let hdrOutput = OutputColor(primaries: .bt2020, transfer: .smpte2084, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata()))

    @Test func frameWithoutOverlayKeepsThePrewarmedPipeline() throws {
        let program = try DisplayProgram(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
        #expect(program.overlay == .sdr)
        #expect(KernelVariant.prewarmed.contains(program.variant))
        let overlayVariant = try #require(program.overlayVariant)
        #expect(!KernelVariant.prewarmed.contains(overlayVariant), "Compiled on first use")
        #expect(overlayVariant.overlay == .sdr)
        #expect(try DisplayProgram(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)).overlayVariant == nil)
    }

    @Test("Only a pass writing a fixed-point drawable clamps the picture under the overlay")
    func clampsUnderOverlayOnFixedPointTargets() throws {
        let plan = overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size))
        #expect(try DisplayProgram(plan).overlayVariant?.clampsUnderOverlay == true)
        #expect(try DisplayProgram(plan).variant.clampsUnderOverlay == false, "No overlay, the prewarmed pipeline")
        var float = plan
        float.output.pixelFormat = .rgba16Float
        #expect(try DisplayProgram(float).overlayVariant?.clampsUnderOverlay == false)
        var texture = plan
        texture.edit { $0.output = .texture(.overlay) }
        texture.textures = [DisplayTexture(name: .overlay, size: Self.size, pixelFormat: .rgba16Float)]
        #expect(DisplayProgram(texture, pass: texture.fused()).overlayVariant?.clampsUnderOverlay == false)
    }

    @Test func hdrOutputsEncodeOverlaysAtSDRWhite() throws {
        let plan = overlaid(makePlan(
            source: Self.size,
            format: .p010,
            color: Self.pq,
            output: Self.size,
            outputFormat: .rgb10a2Unorm,
            outputColor: Self.hdrOutput
        ))
        let program = try DisplayProgram(plan)
        #expect(program.overlay == .pq)
        #expect(program.overlayColor.params.x == Float(0.0203))
    }

    /// BT.2087's BT.709 → BT.2020 matrix, by rows; BT.709 stays as it is.
    @Test func primariesConversion() {
        let bt2020 = DisplayProgram.overlayColor(.init(primaries: .bt2020, curve: .smpte2084, hdrWhite: 203))
        let expected: [SIMD4<Float>] = [SIMD4(0.6274, 0.3293, 0.0433, 0), SIMD4(0.0691, 0.9195, 0.0114, 0), SIMD4(0.0164, 0.0880, 0.8956, 0)]
        for (row, reference) in zip([bt2020.toOutputR, bt2020.toOutputG, bt2020.toOutputB], expected) {
            let difference = row - reference
            #expect(difference.max() < 2e-4 && difference.min() > -2e-4, "\(row) ≠ \(reference)")
        }
        let bt709 = DisplayProgram.overlayColor(.init(primaries: .bt709, curve: .srgb, hdrWhite: 203))
        #expect([bt709.toOutputR, bt709.toOutputG, bt709.toOutputB] == [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0)])
    }

    @Test func rectScalesWithTheTarget() throws {
        let program = try DisplayProgram(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
        let image = try makeOverlayImage(size: PixelSize(width: 8, height: 4)) { _, _ in .zero }
        let target = OverlayTarget(size: PixelSize(width: 16, height: 8), video: PixelRect(x: 0, y: 0, width: 16, height: 8))
        let frame = OverlayFrame(image: image, rect: PixelRect(x: 4, y: 2, width: 8, height: 4), target: target)
        #expect(program.overlayUniforms(frame, target: Self.size).rect == SIMD4(8, 4, 16, 8))
    }

    /// An overlay drawn for a target of another aspect ratio is letterboxed, not stretched.
    @Test func rectKeepsTheAspectRatio() throws {
        let program = try DisplayProgram(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
        let image = try makeOverlayImage(size: PixelSize(width: 8, height: 4)) { _, _ in .zero }
        let target = OverlayTarget(size: Self.size, video: PixelRect(x: 0, y: 0, width: 32, height: 16))
        let frame = OverlayFrame(image: image, rect: PixelRect(x: 4, y: 2, width: 8, height: 4), target: target)
        #expect(program.overlayUniforms(frame, target: PixelSize(width: 64, height: 64)).rect == SIMD4(8, 20, 16, 8))
    }
}

extension Metal4Tests {
    @Suite("Overlay")
    struct OverlayTests {
        static let size = OverlayProgramTests.size
        static let gray = YCbCr(y: 126, cb: 128, cr: 128)

        /// Opaque red on the left half, 50% white on the right.
        static func image() throws -> CVPixelBuffer {
            try makeOverlayImage(size: PixelSize(width: 16, height: 8)) { x, _ in
                x < 8 ? SIMD4(255, 0, 0, 255) : SIMD4(128, 128, 128, 128)
            }
        }

        static func frame(_ image: CVPixelBuffer, rect: PixelRect, target: PixelSize = size) -> OverlayFrame {
            OverlayFrame(
                image: image,
                rect: rect,
                target: OverlayTarget(size: target, video: PixelRect(x: 0, y: 0, width: target.width, height: target.height))
            )
        }

        func render(_ harness: Harness, _ buffer: CVPixelBuffer, color: ColorInfo = .bt709, overlay: OverlayFrame?) {
            harness.pipeline.render(makeFrame(buffer, color: color), overlay: overlay, for: vsync())
            harness.submitter.waitUntilIdle()
        }

        @Test("SDR: premultiplied overlay over the video, video elsewhere")
        func blendsOverSDR() throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.gray }
            let harness = try Harness(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
            try render(harness, buffer, overlay: Self.frame(Self.image(), rect: PixelRect(x: 8, y: 4, width: 16, height: 8)))

            let video = expectedRGB(Self.gray, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            func mixed(_ value: Int) -> Int { Int((Double(value) * (1 - 128.0 / 255) + 128).rounded()) }
            #expect(readPixel(harness.presenter, x: 2, y: 2) == video)
            #expect(readPixel(harness.presenter, x: 10, y: 6) == RGB(red: 255, green: 0, blue: 0))
            let half = readPixel(harness.presenter, x: 20, y: 6)
            #expect(half.isClose(to: RGB(red: mixed(video.red), green: mixed(video.green), blue: mixed(video.blue)), tolerance: 1), "\(half)")
            #expect(readPixel(harness.presenter, x: 20, y: 13) == video)
            #expect(harness.pipeline.lastEncodedPassCount == 1)
        }

        @Test("On a fixed-point target the overlay blends over the picture clamped, as the target holds it")
        func blendsOverClampedPicture() throws {
            let white = YCbCr(y: 254, cb: 128, cr: 128)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in white }
            let harness = try Harness(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
            let black = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(0, 0, 0, 128) }
            render(harness, buffer, overlay: Self.frame(black, rect: PixelRect(x: 0, y: 0, width: 8, height: 8)))
            // Over super-white (about 1.087) it would be 139.
            let half = Int((255 * (1 - 128.0 / 255)).rounded())
            #expect(readPixel(harness.presenter, x: 4, y: 4).isClose(to: RGB(red: half, green: half, blue: half), tolerance: 1))
            #expect(readPixel(harness.presenter, x: 20, y: 4) == RGB(red: 255, green: 255, blue: 255))
        }

        @Test("Without an overlay the frame renders as without the step")
        func noOverlayMatchesMinimal() throws {
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: Self.size) { _, _ in Self.gray }
            let harness = try Harness(overlaid(makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)))
            try render(harness, buffer, overlay: Self.frame(Self.image(), rect: PixelRect(x: 0, y: 0, width: 16, height: 8)))
            render(harness, buffer, overlay: nil)
            let video = expectedRGB(Self.gray, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 2, y: 2) == video)
        }

        @Test("Overlays cover the letterbox and scale with the target")
        func coversLetterboxScaled() throws {
            let source = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: source) { _, _ in Self.gray }
            let harness = try Harness(overlaid(makePlan(source: source, format: .nv12, color: .bt709, output: Self.size)))
            // Drawn for a target half the size: covers the whole output.
            let red = try makeOverlayImage(size: PixelSize(width: 16, height: 8)) { _, _ in SIMD4(255, 0, 0, 255) }
            let half = PixelSize(width: 16, height: 8)
            render(harness, buffer, overlay: Self.frame(red, rect: PixelRect(x: 0, y: 0, width: 16, height: 8), target: half))
            for (x, y) in [(1, 1), (16, 8), (30, 14)] {
                #expect(readPixel(harness.presenter, x: x, y: y) == RGB(red: 255, green: 0, blue: 0), "(\(x), \(y))")
            }
        }

        /// Opaque white over black: SDR white (203 cd/m²) in PQ and HLG.
        @Test(arguments: [TransferCharacteristics.smpte2084, .aribStdB67])
        func hdrWhiteIsSDRWhite(transfer: TransferCharacteristics) throws {
            let color = ColorInfo(primaries: .bt2020, transfer: transfer, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
            let output = OutputColor(primaries: .bt2020, transfer: transfer, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata()))
            let buffer = try makePixelBuffer(.p010, range: .limited, size: Self.size) { _, _ in YCbCr(y: 64, cb: 512, cr: 512) }
            let plan = makePlan(source: Self.size, format: .p010, color: color, output: Self.size, outputFormat: .rgb10a2Unorm, outputColor: output)
            let harness = try Harness(overlaid(plan))
            let white = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(255, 255, 255, 255) }
            render(harness, buffer, color: color, overlay: Self.frame(white, rect: PixelRect(x: 0, y: 0, width: 8, height: 8)))

            let signal = transfer == .smpte2084 ? PerceptualQuantizer.signal(nits: 203) : AdjustReference.hlgSignal(203.0 / 10_000)
            let code = Int((signal * 1023).rounded())
            #expect(readPixel(harness.presenter, x: 4, y: 4).isClose(to: RGB(red: code, green: code, blue: code), tolerance: 1))
            #expect(readPixel(harness.presenter, x: 20, y: 4) == RGB(red: 0, green: 0, blue: 0))
        }

        /// Opaque white over black on the graph's extended linear Display P3: SDR white is 1.
        @Test func linearWhiteIsOne() throws {
            let color = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
            let buffer = try makePixelBuffer(.p010, range: .limited, size: Self.size) { _, _ in YCbCr(y: 64, cb: 512, cr: 512) }
            let plan = toneMapped(makePlan(source: Self.size, format: .p010, color: color, output: Self.size), sourcePeak: 1000, targetPeak: nil)
            let harness = try Harness(overlaid(plan))
            let white = try makeOverlayImage(size: PixelSize(width: 8, height: 8)) { _, _ in SIMD4(255, 255, 255, 255) }
            render(harness, buffer, color: color, overlay: Self.frame(white, rect: PixelRect(x: 0, y: 0, width: 8, height: 8)))

            let overlay = readLinearPixel(harness.presenter, x: 4, y: 4)
            #expect(abs(overlay.x - 1) < 0.002 && abs(overlay.y - 1) < 0.002 && abs(overlay.z - 1) < 0.002, "\(overlay)")
            #expect(readLinearPixel(harness.presenter, x: 20, y: 4) == .zero)
        }
    }
}
