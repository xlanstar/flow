import FlowMedia
import Foundation
import simd

/// The test frame, designed at 320×180 and scaled by whole multiples:
///
/// - rows 0–55: 100% bars (white, yellow, cyan, green, magenta, red, blue, black): matrix and gamut
/// - rows 56–99: mid colors (skin, orange, sky, foliage…): hue and saturation
/// - rows 100–129: gray wedge with steps near black and white: range and transfer
/// - rows 130–145: continuous gray ramp: banding, by eye
/// - rows 146–179: red/blue 2-pixel stripes, vertical then horizontal (chroma siting, by eye), then the frame number
///   as 8 white/black blocks, MSB first: frame order
///
/// Measured patches skip `inset` pixels at their edges, where chroma subsampling legitimately bleeds.
enum Pattern {
    static let size = PixelSize(width: 320, height: 180)
    static let inset = 4
    static let codeBits = 8

    struct Patch {
        var name: String
        /// At 320×180.
        var rect: PixelRect
        var color: SIMD3<Double>
    }

    static let bars: [(String, SIMD3<Double>)] = [
        ("white", [1, 1, 1]), ("yellow", [1, 1, 0]), ("cyan", [0, 1, 1]), ("green", [0, 1, 0]),
        ("magenta", [1, 0, 1]), ("red", [1, 0, 0]), ("blue", [0, 0, 1]), ("black", [0, 0, 0]),
    ]

    static let colors: [(String, SIMD3<Double>)] = [
        ("light skin", [0.87, 0.67, 0.55]), ("dark skin", [0.45, 0.31, 0.24]), ("orange", [1, 0.5, 0]),
        ("sky", [0.35, 0.55, 0.85]), ("foliage", [0.30, 0.45, 0.20]), ("purple", [0.50, 0.20, 0.60]),
        ("75% red", [0.75, 0, 0]), ("75% cyan", [0, 0.75, 0.75]),
    ]

    static let wedge: [Double] = [0, 0.02, 0.04, 0.06, 0.08, 0.10, 0.20, 0.30, 0.40, 0.50, 0.60, 0.70, 0.80, 0.90, 0.95, 1]

    static let patches: [Patch] = {
        var patches: [Patch] = []
        for (index, (name, color)) in bars.enumerated() {
            patches.append(Patch(name: name, rect: PixelRect(x: index * 40, y: 0, width: 40, height: 56), color: color))
        }
        for (index, (name, color)) in colors.enumerated() {
            patches.append(Patch(name: name, rect: PixelRect(x: index * 40, y: 56, width: 40, height: 44), color: color))
        }
        for (index, level) in wedge.enumerated() {
            let name = "gray \(Int((level * 100).rounded()))%"
            patches.append(Patch(name: name, rect: PixelRect(x: index * 20, y: 100, width: 20, height: 30), color: SIMD3(repeating: level)))
        }
        return patches
    }()

    /// Block of frame-number bit `bit` (0 = MSB) at 320×180, including its 2-pixel gray frame.
    static func codeBlock(_ bit: Int) -> PixelRect {
        PixelRect(x: 160 + bit * 20, y: 146, width: 20, height: 34)
    }

    /// Design value at (`x`, `y`) of 320×180: R'G'B' in [0, 1].
    static func value(x: Int, y: Int, frame: Int) -> SIMD3<Double> {
        let red = SIMD3<Double>(1, 0, 0), blue = SIMD3<Double>(0, 0, 1), gray = SIMD3<Double>(repeating: 0.5)
        switch y {
        case ..<56:
            return bars[x / 40].1
        case ..<100:
            return colors[x / 40].1
        case ..<130:
            return SIMD3(repeating: wedge[x / 20])
        case ..<146:
            return SIMD3(repeating: Double(x) / Double(size.width - 1))
        default:
            if x < 64 { return (x / 2).isMultiple(of: 2) ? red : blue }
            if x < 128 { return ((y - 146) / 2).isMultiple(of: 2) ? red : blue }
            if x < 160 { return gray }
            let block = codeBlock((x - 160) / 20)
            let (column, row) = (x - block.x, y - block.y)
            guard column >= 2, column < block.width - 2, row >= 2, row < block.height - 2 else { return gray }
            let on = frame >> (codeBits - 1 - (x - 160) / 20) & 1 == 1
            return SIMD3(repeating: on ? 1 : 0)
        }
    }

    /// How a case stores the design values.
    struct Encoding {
        var gray: Bool
        var matrix: MatrixCoefficients
        var transfer: TransferCharacteristics

        init(_ testCase: Case) {
            gray = testCase.isGray
            matrix = testCase.color.matrix
            transfer = testCase.color.transfer
        }

        /// Stored R'G'B'. Monochrome keeps only luma; PQ and HLG put SDR white at 203 cd/m², so HDR looks like SDR.
        func signal(_ design: SIMD3<Double>) -> SIMD3<Double> {
            var value = design
            if gray {
                let (kr, kb) = ColorMath.lumaWeights(matrix)
                value = SIMD3(repeating: kr * value.x + (1 - kr - kb) * value.y + kb * value.z)
            }
            guard transfer.isHDR else { return value }
            func convert(_ code: Double) -> Double { ColorMath.signal(ColorMath.linear(code, .bt709), transfer) }
            return SIMD3(convert(value.x), convert(value.y), convert(value.z))
        }
    }

    static func scale(of size: PixelSize) -> Int {
        precondition(size.width % Self.size.width == 0 && size.width / Self.size.width * Self.size.height == size.height)
        return size.width / Self.size.width
    }

    /// One frame as `rgb48le` for ffmpeg's rawvideo input.
    static func rawFrame(_ frame: Int, size: PixelSize, encoding: Encoding) -> Data {
        let scale = scale(of: size)
        var row = [UInt16](repeating: 0, count: size.width * 3)
        var data = Data(capacity: size.width * size.height * 6)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let signal = encoding.signal(value(x: x / scale, y: y / scale, frame: frame))
                for channel in 0..<3 {
                    row[x * 3 + channel] = UInt16((min(max(signal[channel], 0), 1) * 65_535).rounded()).littleEndian
                }
            }
            row.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    /// What the case should look like: the stored signal decoded with the color it was encoded in.
    static func reference(_ testCase: Case, frame: Int) -> LightImage {
        let encoding = Encoding(testCase)
        let size = testCase.size
        let scale = scale(of: size)
        let toXYZ = ColorMath.toXYZ(testCase.color.primaries)
        let transfer = testCase.color.transfer
        var image = LightImage(size: size)
        for y in 0..<size.height {
            for x in 0..<size.width {
                let signal = encoding.signal(value(x: x / scale, y: y / scale, frame: frame))
                let light = SIMD3(ColorMath.linear(signal.x, transfer), ColorMath.linear(signal.y, transfer), ColorMath.linear(signal.z, transfer))
                image[x, y] = toXYZ * light
            }
        }
        return image
    }
}

/// CIE XYZ per pixel, Y = 1 at SDR white.
struct LightImage {
    let size: PixelSize
    var pixels: [SIMD3<Double>]

    init(size: PixelSize) {
        self.size = size
        pixels = Array(repeating: .zero, count: size.width * size.height)
    }

    subscript(x: Int, y: Int) -> SIMD3<Double> {
        get { pixels[y * size.width + x] }
        set { pixels[y * size.width + x] = newValue }
    }

    /// Mean XYZ inside `rect` (at 320×180) shrunk by `Pattern.inset`.
    func mean(of rect: PixelRect, inset: Int = Pattern.inset) -> SIMD3<Double> {
        let scale = Pattern.scale(of: size)
        let x0 = (rect.x + inset) * scale, x1 = (rect.x + rect.width - inset) * scale
        let y0 = (rect.y + inset) * scale, y1 = (rect.y + rect.height - inset) * scale
        var sum = SIMD3<Double>.zero
        for y in y0..<y1 {
            for x in x0..<x1 {
                sum += self[x, y]
            }
        }
        return sum / Double((x1 - x0) * (y1 - y0))
    }

    /// The frame number in the code blocks; luminance above half of SDR white is a one.
    var frameNumber: Int {
        var number = 0
        for bit in 0..<Pattern.codeBits {
            number = number << 1 | (mean(of: Pattern.codeBlock(bit), inset: 5).y > 0.5 ? 1 : 0)
        }
        return number
    }
}
