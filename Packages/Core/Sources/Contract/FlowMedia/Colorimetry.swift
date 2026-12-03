public import simd

extension ColorPrimaries {
    /// Linear RGB → CIE XYZ, Y = 1 at white (SMPTE RP 177); `nil` without `chromaticities`.
    public var rgbToXYZ: simd_double3x3? {
        guard let xy = chromaticities else { return nil }
        func xyz(_ point: SIMD2<Double>) -> SIMD3<Double> { SIMD3(point.x / point.y, 1, (1 - point.x - point.y) / point.y) }
        let primaries = simd_double3x3(columns: (xyz(xy[0]), xyz(xy[1]), xyz(xy[2])))
        let scale = primaries.inverse * xyz(xy[3])
        return simd_double3x3(columns: (primaries[0] * scale.x, primaries[1] * scale.y, primaries[2] * scale.z))
    }

    /// Linear RGB in these primaries → `target`, white kept; the identity when they are equal, `nil` when either has
    /// no `chromaticities`.
    public func conversion(to target: ColorPrimaries) -> simd_double3x3? {
        guard let source = rgbToXYZ, let destination = target.rgbToXYZ else { return nil }
        return target == self ? matrix_identity_double3x3 : destination.inverse * source
    }
}

/// SMPTE ST 2084 (PQ).
public enum PerceptualQuantizer {
    /// Inverse EOTF: display light in cd/m² → signal in [0, 1] (10000 cd/m² → 1).
    public static func signal(nits: Double) -> Double {
        let (m1, m2, c1, c2, c3) = (0.1593017578125, 78.84375, 0.8359375, 18.8515625, 18.6875)
        let y = pow(max(nits / 10_000, 0), m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }
}
