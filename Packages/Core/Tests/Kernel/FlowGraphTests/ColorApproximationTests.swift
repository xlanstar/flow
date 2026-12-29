@testable import FlowGraph
import FlowMedia
import FlowModuleAPI
import Foundation
import Testing

/// The approximation table (docs/architecture/rendering.md#output-color); update with the command in
/// `DisplayPlanSnapshotTests.swift`.
struct ColorApproximationTests {
    struct Table: Encodable {
        /// H.273 matrix → `yuvToRGB.matrix`.
        var matrix: [String: String]
        /// Source primaries → source transfer → drawable "primaries/transfer".
        var output: [String: [String: String]]
    }

    @Test func matchesGolden() throws {
        let table = Table(
            matrix: Dictionary(uniqueKeysWithValues: MatrixCoefficients.allCases.map { ($0.rawValue, ColorApproximation.matrix($0).rawValue) }),
            output: Dictionary(uniqueKeysWithValues: ColorPrimaries.allCases.map { primaries in
                (primaries.rawValue, Dictionary(uniqueKeysWithValues: TransferCharacteristics.allCases.map { transfer in
                    let output = Self.output(primaries, transfer)
                    return (transfer.rawValue, "\(output.primaries.rawValue)/\(output.transfer.rawValue)")
                }))
            })
        )
        try DisplayPlanSnapshotTests.expectGolden(DisplayPlanSnapshotTests.canonical(JSONEncoder().encode(table)), named: "color-approximation")
    }

    @Test func approximationsAreFixedPoints() throws {
        // A step's matrices are the `MatrixCoefficients` of the same names.
        for matrix in DisplayStep.YUVMatrix.allCases {
            #expect(try ColorApproximation.matrix(#require(MatrixCoefficients(rawValue: matrix.rawValue))) == matrix)
        }
        for primaries in ColorPrimaries.allCases {
            for transfer in TransferCharacteristics.allCases {
                let resolved = Self.output(primaries, transfer)
                #expect(Self.output(resolved.primaries, resolved.transfer) == resolved)
                // Tone mapping and EDR follow the source, so approximation must keep it HDR or SDR.
                #expect(resolved.transfer.isHDR == transfer.isHDR)
            }
        }
    }

    /// Display P3 PQ used to be tagged with the sRGB curve while EDR and HDR10 metadata were on.
    /// Approximations land on what the runtimes and the presenters' capability express.
    @Test func approximationsAreInTheContract() {
        for primaries in ColorPrimaries.allCases {
            for transfer in TransferCharacteristics.allCases {
                let resolved = Self.output(primaries, transfer)
                #expect(OutputCapability.compositor.canTag(resolved.primaries, resolved.transfer))
                #expect(resolved.primaries.chromaticities?.count == 4, "Overlays convert to these primaries")
            }
        }
    }

    /// For a compositor, which tags every standard color space.
    static func output(_ primaries: ColorPrimaries, _ transfer: TransferCharacteristics) -> OutputColorSpace {
        ColorApproximation.output(primaries: primaries, transfer: transfer, in: .compositor) ?? OutputColorSpace(.unspecified, .unspecified)
    }

    /// A capability without the table's choice falls back to BT.709, then to any color space of the same range.
    @Test func fallsBackWithinTheCapability() {
        let p3 = OutputCapability(
            colorSpaces: [OutputColorSpace(.smpte432, .srgb), OutputColorSpace(.smpte432, .smpte2084)],
            pixelFormats: [.bgra8Unorm],
            toneMapsHDR: true
        )
        #expect(ColorApproximation.output(primaries: .bt709, transfer: .bt709, in: p3) == OutputColorSpace(.smpte432, .srgb))
        #expect(ColorApproximation.output(primaries: .bt2020, transfer: .smpte2084, in: p3) == OutputColorSpace(.smpte432, .smpte2084))
        #expect(ColorApproximation.output(primaries: .bt2020, transfer: .aribStdB67, in: p3) == nil)
        #expect(ColorApproximation.output(primaries: .bt2020, transfer: .bt709, in: .sdr) == OutputColorSpace(.bt2020, .bt709))
    }

    @Test func displayP3KeepsHDR() throws {
        let plan = try DisplayGraph.plan(DisplayGraphInput(
            source: StreamSpec(
                size: PixelSize(width: 1920, height: 1080),
                pixelFormat: .p010,
                color: ColorInfo(primaries: .smpte432, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft),
                geometry: .identity
            ),
            outputSize: PixelSize(width: 1920, height: 1080),
            headroom: 4
        ))
        #expect(plan.output.color.primaries == .smpte432)
        #expect(plan.output.color.transfer == .smpte2084)
        #expect(plan.output.color.dynamicRange == .extended)
    }

    @Test func planCarriesApproximatedMatrixAndSourceAsIs() throws {
        let color = ColorInfo(primaries: .bt470bg, transfer: .smpte170m, matrix: .bt470bg, range: .limited, chromaLocation: .left)
        let plan = try DisplayGraphTests.compile(.nv12, color: color)
        #expect(plan.source.color == color)
        #expect(plan.passes[0].fused?.source?.yuvToRGB.matrix == .smpte170m)
        #expect(plan.output.color.primaries == .bt470bg)
        #expect(plan.output.color.transfer == .bt709)
    }
}
