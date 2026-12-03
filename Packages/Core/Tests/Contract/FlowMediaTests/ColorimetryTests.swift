import FlowMedia
import simd
import Testing

struct ColorimetryTests {
    /// ST 2084 reference points.
    @Test(arguments: [(100.0, 0.5081), (203, 0.5806), (1000, 0.7518), (10_000, 1)])
    func pqSignal(nits: Double, signal: Double) {
        #expect(abs(PerceptualQuantizer.signal(nits: nits) - signal) < 1e-4)
    }

    @Test func pqClampsNegativeLight() {
        #expect(PerceptualQuantizer.signal(nits: -1) == PerceptualQuantizer.signal(nits: 0))
    }

    /// BT.2087's BT.709 → BT.2020 matrix.
    @Test func primariesConversion() throws {
        let matrix = try #require(ColorPrimaries.bt709.conversion(to: .bt2020)).transpose
        let expected: [SIMD3<Double>] = [SIMD3(0.6274, 0.3293, 0.0433), SIMD3(0.0691, 0.9195, 0.0114), SIMD3(0.0164, 0.0880, 0.8956)]
        for (index, reference) in expected.enumerated() {
            let difference = matrix[index] - reference
            #expect(difference.max() < 2e-4 && difference.min() > -2e-4, "\(matrix[index]) ≠ \(reference)")
            #expect(abs(matrix[index].sum() - 1) < 1e-9, "White stays white")
        }
    }

    @Test func sameOrUnknownPrimaries() {
        #expect(ColorPrimaries.bt2020.conversion(to: .bt2020) == matrix_identity_double3x3)
        #expect(ColorPrimaries.film.conversion(to: .bt709) == nil)
        #expect(ColorPrimaries.bt709.conversion(to: .unspecified) == nil)
    }

    /// Y of white is 1, and of each primary its luma weight (BT.709: Kr 0.2126, Kb 0.0722).
    @Test func rgbToXYZ() throws {
        let matrix = try #require(ColorPrimaries.bt709.rgbToXYZ)
        #expect(abs((matrix * SIMD3(1, 1, 1)).y - 1) < 1e-12)
        #expect(abs(matrix[0].y - 0.2126) < 1e-4)
        #expect(abs(matrix[2].y - 0.0722) < 1e-4)
    }
}
