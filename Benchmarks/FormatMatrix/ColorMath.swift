import FlowMedia
import Foundation
import simd

/// Signal ↔ light, independent of CoreGraphics, so the reference and Flow's output decode the same way and HDR is not
/// tone mapped behind our back; and of Flow's own color math (`PerceptualQuantizer`, `ColorPrimaries.rgbToXYZ`), so a mistake there
/// shows up against the reference instead of on both sides. Light is linear and relative to SDR white: 1 = SDR white =
/// 203 cd/m² for PQ and HLG (BT.2408). BT.709-family curves decode with the inverse OETF, as macOS's `itur_709` color space does.
enum ColorMath {
    static let sdrWhite = 203.0

    // MARK: Transfer

    static func linear(_ signal: Double, _ transfer: TransferCharacteristics) -> Double {
        let code = min(max(signal, 0), 1)
        switch transfer {
        case .srgb:
            return code <= 0.04045 ? code / 12.92 : pow((code + 0.055) / 1.055, 2.4)
        case .gamma22:
            return pow(code, 2.2)
        case .gamma28:
            return pow(code, 2.8)
        case .smpte240m:
            return code < 0.0913 ? code / 4 : pow((code + 0.1115) / 1.1115, 1 / 0.45)
        case .linear:
            return code
        case .smpte2084:
            return pqNits(code) / sdrWhite
        case .aribStdB67:
            // Per channel: the reference is made with the inverse, so the luminance-based OOTF need not be modeled.
            return pow(hlgScene(code), 1.2) * 1000 / sdrWhite
        case .smpte428:
            return pow(code, 2.6) * 52.37 / 48
        default:
            return code < 0.081 ? code / 4.5 : pow((code + 0.099) / 1.099, 1 / 0.45)
        }
    }

    /// Inverse of `linear` for the HDR curves the pattern is made in.
    static func signal(_ light: Double, _ transfer: TransferCharacteristics) -> Double {
        switch transfer {
        case .smpte2084:
            return pqSignal(light * sdrWhite)
        case .aribStdB67:
            return hlgSignal(pow(max(light * sdrWhite / 1000, 0), 1 / 1.2))
        default:
            let clamped = min(max(light, 0), 1)
            return clamped < 0.018 ? clamped * 4.5 : 1.099 * pow(clamped, 0.45) - 0.099
        }
    }

    private static let pq = (m1: 2610.0 / 16_384, m2: 2523.0 / 4096 * 128, c1: 3424.0 / 4096, c2: 2413.0 / 4096 * 32, c3: 2392.0 / 4096 * 32)

    static func pqNits(_ code: Double) -> Double {
        let power = pow(code, 1 / pq.m2)
        return 10_000 * pow(max(power - pq.c1, 0) / (pq.c2 - pq.c3 * power), 1 / pq.m1)
    }

    static func pqSignal(_ nits: Double) -> Double {
        let y = pow(min(max(nits / 10_000, 0), 1), pq.m1)
        return pow((pq.c1 + pq.c2 * y) / (1 + pq.c3 * y), pq.m2)
    }

    private static let hlg = (a: 0.17883277, b: 0.28466892, c: 0.55991073)

    static func hlgScene(_ code: Double) -> Double {
        code <= 0.5 ? code * code / 3 : (exp((code - hlg.c) / hlg.a) + hlg.b) / 12
    }

    static func hlgSignal(_ scene: Double) -> Double {
        let light = min(max(scene, 0), 1)
        return light <= 1.0 / 12 ? sqrt(3 * light) : hlg.a * log(12 * light - hlg.b) + hlg.c
    }

    // MARK: Primaries

    /// Red, green, blue, white as CIE 1931 xy.
    static func chromaticities(_ primaries: ColorPrimaries) -> [SIMD2<Double>] {
        let d65 = SIMD2(0.3127, 0.3290)
        let illuminantC = SIMD2(0.310, 0.316)
        switch primaries {
        case .bt470m: return [SIMD2(0.67, 0.33), SIMD2(0.21, 0.71), SIMD2(0.14, 0.08), illuminantC]
        case .bt470bg: return [SIMD2(0.64, 0.33), SIMD2(0.29, 0.60), SIMD2(0.15, 0.06), d65]
        case .smpte170m, .smpte240m: return [SIMD2(0.630, 0.340), SIMD2(0.310, 0.595), SIMD2(0.155, 0.070), d65]
        case .film: return [SIMD2(0.681, 0.319), SIMD2(0.243, 0.692), SIMD2(0.145, 0.049), illuminantC]
        case .bt2020: return [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), d65]
        case .smpte431: return [SIMD2(0.680, 0.320), SIMD2(0.265, 0.690), SIMD2(0.150, 0.060), SIMD2(0.314, 0.351)]
        case .smpte432: return [SIMD2(0.680, 0.320), SIMD2(0.265, 0.690), SIMD2(0.150, 0.060), d65]
        case .ebu3213: return [SIMD2(0.630, 0.340), SIMD2(0.295, 0.605), SIMD2(0.155, 0.077), d65]
        default: return [SIMD2(0.64, 0.33), SIMD2(0.30, 0.60), SIMD2(0.15, 0.06), d65]
        }
    }

    /// Linear RGB → XYZ (Y = 1 at white).
    static func toXYZ(_ primaries: ColorPrimaries) -> simd_double3x3 {
        let points = chromaticities(primaries)
        func xyz(_ point: SIMD2<Double>) -> SIMD3<Double> { SIMD3(point.x / point.y, 1, (1 - point.x - point.y) / point.y) }
        let matrix = simd_double3x3(columns: (xyz(points[0]), xyz(points[1]), xyz(points[2])))
        let scale = matrix.inverse * xyz(points[3])
        return simd_double3x3(columns: (matrix.columns.0 * scale.x, matrix.columns.1 * scale.y, matrix.columns.2 * scale.z))
    }

    static let displayP3FromXYZ = toXYZ(.smpte432).inverse

    // MARK: Matrix

    /// Kr, Kb of a Y'CbCr matrix.
    static func lumaWeights(_ matrix: MatrixCoefficients) -> (kr: Double, kb: Double) {
        switch matrix {
        case .bt2020NCL, .bt2020CL: (0.2627, 0.0593)
        case .smpte170m, .bt470bg: (0.299, 0.114)
        case .smpte240m: (0.212, 0.087)
        case .fcc: (0.30, 0.11)
        default: (0.2126, 0.0722)
        }
    }

    // MARK: Lab

    static let whiteD65 = SIMD3(0.95047, 1.0, 1.08883)

    static func lab(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        func f(_ ratio: Double) -> Double {
            let clamped = max(ratio, 0)
            return clamped > 216.0 / 24_389 ? cbrt(clamped) : (24_389.0 / 27 * clamped + 16) / 116
        }
        let n = xyz / whiteD65
        let (fx, fy, fz) = (f(n.x), f(n.y), f(n.z))
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    static func deltaE76(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        simd_distance(a, b)
    }

    /// CIEDE2000.
    static func deltaE2000(_ lab1: SIMD3<Double>, _ lab2: SIMD3<Double>) -> Double {
        let (l1, a1, b1) = (lab1.x, lab1.y, lab1.z)
        let (l2, a2, b2) = (lab2.x, lab2.y, lab2.z)
        let c1 = hypot(a1, b1), c2 = hypot(a2, b2)
        let cMean = (c1 + c2) / 2
        let chromaWeight = 0.5 * (1 - sqrt(pow(cMean, 7) / (pow(cMean, 7) + pow(25, 7))))
        let a1p = (1 + chromaWeight) * a1, a2p = (1 + chromaWeight) * a2
        let c1p = hypot(a1p, b1), c2p = hypot(a2p, b2)
        func hue(_ b: Double, _ a: Double) -> Double {
            guard a != 0 || b != 0 else { return 0 }
            let angle = atan2(b, a) * 180 / .pi
            return angle < 0 ? angle + 360 : angle
        }
        let h1p = hue(b1, a1p), h2p = hue(b2, a2p)
        let dLp = l2 - l1
        let dCp = c2p - c1p
        var dhp = 0.0
        if c1p * c2p != 0 {
            dhp = h2p - h1p
            if dhp > 180 { dhp -= 360 } else if dhp < -180 { dhp += 360 }
        }
        let dHp = 2 * sqrt(c1p * c2p) * sin(dhp * .pi / 360)
        let lMean = (l1 + l2) / 2
        let cpMean = (c1p + c2p) / 2
        var hpMean = h1p + h2p
        if c1p * c2p != 0 {
            if abs(h1p - h2p) > 180 { hpMean += h1p + h2p < 360 ? 360 : -360 }
            hpMean /= 2
        }
        let hueWeight = 1 - 0.17 * cos((hpMean - 30) * .pi / 180) + 0.24 * cos(2 * hpMean * .pi / 180)
            + 0.32 * cos((3 * hpMean + 6) * .pi / 180) - 0.20 * cos((4 * hpMean - 63) * .pi / 180)
        let dTheta = 30 * exp(-pow((hpMean - 275) / 25, 2))
        let rc = 2 * sqrt(pow(cpMean, 7) / (pow(cpMean, 7) + pow(25, 7)))
        let sl = 1 + 0.015 * pow(lMean - 50, 2) / sqrt(20 + pow(lMean - 50, 2))
        let sc = 1 + 0.045 * cpMean
        let sh = 1 + 0.015 * cpMean * hueWeight
        let rt = -sin(2 * dTheta * .pi / 180) * rc
        let terms = SIMD3(dLp / sl, dCp / sc, dHp / sh)
        return sqrt(terms.x * terms.x + terms.y * terms.y + terms.z * terms.z + rt * terms.y * terms.z)
    }

    // MARK: Display

    /// XYZ → Display P3 signal in [0, 1] for the sheet: SDR white maps to 1, brighter light clips.
    static func displayP3(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        let rgb = displayP3FromXYZ * xyz
        func encode(_ light: Double) -> Double {
            let clamped = min(max(light, 0), 1)
            return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
        }
        return SIMD3(encode(rgb.x), encode(rgb.y), encode(rgb.z))
    }
}
