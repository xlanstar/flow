@_spi(Benchmark) @testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import FlowShaderABI
import Testing

extension Metal4Tests {
    /// Linearization and sigmoidization around a scale node (docs/architecture/rendering.md#built-in-steps).
    @Suite("Scaling light")
    struct LightTests {
        /// `plan` split as `FlowGraph` does in `light` without a scale node that binds: the source to the light in one
        /// pass, then bilinear `scale` and back to the source's transfer function in the next.
        static func split(_ plan: DisplayPlan, sigmoid: Bool) -> DisplayPlan {
            var plan = plan
            let transfer = plan.source.color.transfer
            let name: DisplayTextureName = sigmoid ? .sigmoid : .linear
            var into = plan.fused()
            into.scale = false
            into.linearize = .init(transfer: transfer)
            into.sigmoidize = sigmoid ? .standard : nil
            into.output = .texture(name)
            let back = FusedPass(
                fetch: .texture(name),
                scale: true,
                unsigmoidize: sigmoid ? .standard : nil,
                delinearize: .init(transfer: transfer),
                output: .target
            )
            plan.passes = [.fused(into), .fused(back)]
            plan.textures = [DisplayTexture(name: name, size: plan.source.size, pixelFormat: .rgba16Float)]
            return plan
        }

        @Test("Into linear or sigmoid light and back is the identity", arguments: [false, true])
        func roundTrip(sigmoid: Bool) throws {
            let size = PixelSize(width: 16, height: 16)
            let color = YCbCr(y: 81, cb: 90, cr: 240)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in color }
            let harness = try Harness(Self.split(makePlan(source: size, format: .nv12, color: .bt709, output: size), sigmoid: sigmoid))
            harness.renderAndWait(makeFrame(buffer, color: .bt709))
            let expected = expectedRGB(color, matrix: .bt709, range: .limited, bitDepth: 8, outputBits: 8)
            #expect(readPixel(harness.presenter, x: 8, y: 8).isClose(to: expected, tolerance: 1))
            #expect(harness.pipeline.lastEncodedPassCount == 2)
        }

        @Test("PQ goes to light relative to SDR white and back")
        func pqRoundTrip() throws {
            let size = PixelSize(width: 16, height: 16)
            let color = YCbCr(y: 700, cb: 400, cr: 600)
            let hdr = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
            let buffer = try makePixelBuffer(.p010, range: .limited, size: size) { _, _ in color }
            let output = OutputColor(primaries: .bt2020, transfer: .smpte2084, dynamicRange: .extended, toneMapping: .compositor(HDRMetadata()))
            let plan = makePlan(source: size, format: .p010, color: hdr, output: size, outputFormat: .rgb10a2Unorm, outputColor: output)
            let harness = try Harness(Self.split(plan, sigmoid: false))
            harness.renderAndWait(makeFrame(buffer, color: hdr))
            let expected = expectedRGB(color, matrix: .bt2020NCL, range: .limited, bitDepth: 10, outputBits: 10)
            #expect(readPixel(harness.presenter, x: 8, y: 8).isClose(to: expected, tolerance: 2))
        }

        /// Black and white columns averaged by a 2:1 bilinear downscale: half the signal in the source's light, half the
        /// light (0.5^(1/2.4) of the signal) in linear light.
        @Test("Bilinear after linearization averages light, not signal")
        func averagesLight() throws {
            let source = PixelSize(width: 4, height: 2)
            let output = PixelSize(width: 2, height: 1)
            let buffer = try makePixelBuffer(.nv12, range: .full, size: source) { x, _ in
                YCbCr(y: x.isMultiple(of: 2) ? 0 : 255, cb: 128, cr: 128)
            }
            let full = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full)
            let plan = makePlan(source: source, format: .nv12, color: full, output: output)
            let gamma = try Harness(plan)
            gamma.renderAndWait(makeFrame(buffer, color: full))
            let linear = try Harness(Self.split(plan, sigmoid: false))
            linear.renderAndWait(makeFrame(buffer, color: full))
            #expect(abs(readPixel(gamma.presenter, x: 0, y: 0).green - 128) <= 1)
            #expect(abs(readPixel(linear.presenter, x: 0, y: 0).green - 191) <= 1)
        }

        @Test("The sigmoid constants still leave room for the overlay's in a pass's uniform region")
        func uniformsFit() {
            #expect(MemoryLayout<DisplayUniforms>.stride <= DisplayEncoder.overlayUniformOffset)
            #expect(DisplayEncoder.overlayUniformOffset + MemoryLayout<OverlayUniforms>.stride <= DisplayEncoder.uniformStride)
        }
    }
}
