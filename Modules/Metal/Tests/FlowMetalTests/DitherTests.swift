@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

/// `plan` with ordered dither to `bitDepth` appended to its last pass, as `FlowGraph` compiles it.
func dithered(_ plan: DisplayPlan, bitDepth: Int = 8) -> DisplayPlan {
    var plan = plan
    plan.edit(pass: plan.passes.count - 1) { $0.dither = .init(bitDepth: bitDepth) }
    return plan
}

struct DitherProgramTests {
    static let size = PixelSize(width: 64, height: 36)

    @Test func ditherIsAKernelSwitch() throws {
        let plan = makePlan(source: Self.size, format: .nv12, color: .bt709, output: Self.size)
        #expect(try DisplayProgram(dithered(plan)).variant.dither == 8)
        #expect(try DisplayProgram(dithered(plan, bitDepth: 10)).variant.dither == 10)
        #expect(try DisplayProgram(plan).variant.dither == 0)
        let overlaid = try DisplayProgram(dithered(overlaid(plan)))
        #expect(overlaid.overlayVariant?.dither == 8, "After the overlay")
    }
}

extension Metal4Tests {
    @Suite("Dither")
    struct DitherTests {
        /// Y' 127 in limited range is R'G'B' 129.25 in 8 bits: a quarter of each 8×8 block rounds up to 130.
        @Test func ordersThresholdsOverEachBlock() throws {
            let size = PixelSize(width: 16, height: 16)
            let buffer = try makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 127, cb: 128, cr: 128) }
            let plain = try Harness(makePlan(source: size, format: .nv12, color: .bt709, output: size))
            let harness = try Harness(dithered(makePlan(source: size, format: .nv12, color: .bt709, output: size)))
            plain.renderAndWait(makeFrame(buffer, color: .bt709))
            harness.renderAndWait(makeFrame(buffer, color: .bt709))

            #expect(readPixel(plain.presenter, x: 3, y: 3) == RGB(red: 129, green: 129, blue: 129))
            var counts: [Int: Int] = [:]
            for y in 0..<8 {
                for x in 0..<8 {
                    let pixel = readPixel(harness.presenter, x: x, y: y)
                    #expect(pixel.red == pixel.green && pixel.green == pixel.blue)
                    counts[pixel.red, default: 0] += 1
                }
            }
            #expect(counts == [129: 48, 130: 16], "\(counts)")
            // The pattern repeats every 8 pixels.
            #expect(readPixel(harness.presenter, x: 9, y: 10) == readPixel(harness.presenter, x: 1, y: 2))
        }
    }
}
