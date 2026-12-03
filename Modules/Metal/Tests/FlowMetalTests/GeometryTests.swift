@_spi(Benchmark) @testable import FlowMetal
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing

enum Quadrant: String, CaseIterable, CustomTestStringConvertible, Sendable {
    case red, green, blue, white

    var testDescription: String { rawValue }

    var rgb: RGB {
        switch self {
        case .red: RGB(red: 255, green: 0, blue: 0)
        case .green: RGB(red: 0, green: 255, blue: 0)
        case .blue: RGB(red: 0, green: 0, blue: 255)
        case .white: RGB(red: 255, green: 255, blue: 255)
        }
    }

    var code: YCbCr {
        let rgb = rgb
        return quantizedYCbCr(SIMD3(Double(rgb.red), Double(rgb.green), Double(rgb.blue)) / 255, matrix: .bt709, range: .full, bitDepth: 8)
    }
}

/// Display orientation and the expected quadrant colors (top-left, top-right, bottom-left, bottom-right).
struct OrientationCase: CustomTestStringConvertible, Sendable {
    var rotation: Rotation
    var mirrored: Bool
    var expected: [Quadrant]

    var testDescription: String { "\(rotation.degrees)°\(mirrored ? " mirrored" : "")" }
}

extension Metal4Tests {
    @Suite("Rotation, mirror, letterbox")
    struct GeometryTests {
        /// Stored 64×32 picture: red | green over blue | white. Expected display quadrants (top-left, top-right,
        /// bottom-left, bottom-right) after mirroring, then rotating clockwise, derived by hand.
        static let cases: [OrientationCase] = [
            OrientationCase(rotation: .none, mirrored: false, expected: [.red, .green, .blue, .white]),
            OrientationCase(rotation: .clockwise90, mirrored: false, expected: [.blue, .red, .white, .green]),
            OrientationCase(rotation: .clockwise180, mirrored: false, expected: [.white, .blue, .green, .red]),
            OrientationCase(rotation: .clockwise270, mirrored: false, expected: [.green, .white, .red, .blue]),
            OrientationCase(rotation: .none, mirrored: true, expected: [.green, .red, .white, .blue]),
            OrientationCase(rotation: .clockwise90, mirrored: true, expected: [.white, .green, .blue, .red]),
            OrientationCase(rotation: .clockwise180, mirrored: true, expected: [.blue, .white, .red, .green]),
            OrientationCase(rotation: .clockwise270, mirrored: true, expected: [.red, .blue, .green, .white]),
        ]

        static let source = PixelSize(width: 64, height: 32)

        static func pixelBuffer() throws -> CVPixelBuffer {
            try makePixelBuffer(.nv12, range: .full, size: source) { x, y in
                let quadrant: Quadrant = switch (x < source.width / 2, y < source.height / 2) {
                case (true, true): .red
                case (false, true): .green
                case (true, false): .blue
                case (false, false): .white
                }
                return quadrant.code
            }
        }

        @Test(arguments: cases)
        func orientationAndLetterbox(_ orientation: OrientationCase) throws {
            let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full, chromaLocation: .left)
            let output = PixelSize(width: 120, height: 120)
            let plan = makePlan(
                source: Self.source,
                format: .nv12,
                color: color,
                rotation: orientation.rotation,
                mirrored: orientation.mirrored,
                output: output
            )
            let harness = try Harness(plan)

            try harness.renderAndWait(makeFrame(Self.pixelBuffer(), color: color))

            let destination = plan.geometry.destination
            // 2:1 source: letterbox (bars above and below) upright, pillarbox (bars left and right) when quarter-turned.
            #expect(orientation.rotation.isQuarterTurn ? destination.width < output.width : destination.height < output.height)
            for (index, quadrant) in orientation.expected.enumerated() {
                let x = destination.x + destination.width * (index % 2 == 0 ? 1 : 3) / 4
                let y = destination.y + destination.height * (index < 2 ? 1 : 3) / 4
                let actual = readPixel(harness.presenter, x: x, y: y)
                #expect(actual.isClose(to: quadrant.rgb, tolerance: 2), "quadrant \(index) at (\(x), \(y)): \(actual) ≠ \(quadrant)")
            }
            assertBlackOutside(destination, target: harness.presenter, output: output)
        }

        @Test("Pillarbox in a wide output")
        func pillarbox() throws {
            let color = ColorInfo(primaries: .bt709, transfer: .bt709, matrix: .bt709, range: .full, chromaLocation: .left)
            let output = PixelSize(width: 200, height: 50)
            let plan = makePlan(source: Self.source, format: .nv12, color: color, output: output)
            let harness = try Harness(plan)

            try harness.renderAndWait(makeFrame(Self.pixelBuffer(), color: color))

            #expect(plan.geometry.destination == PixelRect(x: 50, y: 0, width: 100, height: 50))
            #expect(readPixel(harness.presenter, x: 75, y: 12).isClose(to: Quadrant.red.rgb, tolerance: 2))
            #expect(readPixel(harness.presenter, x: 125, y: 37).isClose(to: Quadrant.white.rgb, tolerance: 2))
            assertBlackOutside(plan.geometry.destination, target: harness.presenter, output: output)
        }

        /// Every pixel of the bars, plus the one-pixel ring just outside the destination.
        func assertBlackOutside(_ destination: PixelRect, target: OffscreenPresenter, output: PixelSize) {
            let black = RGB(red: 0, green: 0, blue: 0)
            var nonBlack = 0
            for y in 0..<output.height {
                for x in 0..<output.width {
                    let inside = x >= destination.x && x < destination.x + destination.width
                        && y >= destination.y && y < destination.y + destination.height
                    if !inside, readPixel(target, x: x, y: y) != black { nonBlack += 1 }
                }
            }
            #expect(nonBlack == 0, "\(nonBlack) non-black pixels outside \(destination)")
        }
    }
}
