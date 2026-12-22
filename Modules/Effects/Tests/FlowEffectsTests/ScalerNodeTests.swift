@testable import FlowEffects
import Darwin
import FlowMedia
import FlowModuleAPI
import Testing

/// Scalers against signals with known results (docs/architecture/modules.md#effects).
@Suite("Scaler nodes", .requiresMetal4)
struct ScalerNodeTests {
    let runner: NodeRunner

    init() throws {
        runner = try NodeRunner()
    }

    static let interpolating: [ScalerFilter] = [.lanczos, .spline36, .catmullRom]

    /// Weights are normalized: a flat picture stays flat, at any scale.
    @Test("A flat picture stays flat", arguments: ScalerFilter.allCases, [(12, 7), (40, 40), (5, 3)])
    func flat(filter: ScalerFilter, size: (Int, Int)) throws {
        let color = SIMD4<Float>(0.25, 0.5, 0.75, 1)
        let input = try runner.texture(width: 16, height: 16) { _, _ in color }
        let image = try runner.run(ScalerNode(filter), input: input, width: size.0, height: size.1)
        #expect(image.pixels.allSatisfy { difference($0, color) < 1e-4 })
    }

    /// Interpolating filters are 1 at 0 and 0 at the other integers.
    @Test("1:1 is the identity for interpolating filters", arguments: interpolating)
    func identity(filter: ScalerFilter) throws {
        let pixel = { (x: Int, y: Int) in SIMD4<Float>(Float((x * 7 + y * 13) % 17) / 16, Float(x) / 15, Float(y) / 15, 1) }
        let input = try runner.texture(width: 16, height: 16, pixel: pixel)
        let image = try runner.run(ScalerNode(filter), input: input, width: 16, height: 16)
        for y in 0..<16 {
            for x in 0..<16 {
                #expect(difference(image[x, y], pixel(x, y)) < 1e-4, "(\(x), \(y))")
            }
        }
    }

    /// A 2× upscale of a ramp gives the ramp at the output's sample positions away from the edges.
    @Test("Upscaling a ramp follows the ramp", arguments: ScalerFilter.allCases)
    func ramp(filter: ScalerFilter) throws {
        let input = try runner.texture(width: 16, height: 4) { x, _ in SIMD4(Float(x) / 15, 0, 0, 1) }
        let image = try runner.run(ScalerNode(filter), input: input, width: 32, height: 8)
        for x in 8..<24 {
            // Output pixel x sits at input texel (x + 0.5) / 2 − 0.5.
            let expected = ((Float(x) + 0.5) / 2 - 0.5) / 15
            #expect(abs(image[x, 4].x - expected) < 2e-3, "x = \(x)")
        }
    }

    /// Alternating columns at a 3:1 downscale: a filter not widened by the scale would alias them into stripes.
    @Test("Downscaling filters out detail finer than the output", arguments: ScalerFilter.allCases)
    func antialiasing(filter: ScalerFilter) throws {
        let input = try runner.texture(width: 96, height: 6) { x, _ in SIMD4(repeating: x.isMultiple(of: 2) ? 0 : 1) }
        let image = try runner.run(ScalerNode(filter), input: input, width: 32, height: 2)
        for x in 4..<28 {
            #expect(abs(image[x, 1].x - 0.5) < 0.06, "x = \(x): \(image[x, 1].x)")
        }
    }

    static let separable: [ScalerFilter] = [.lanczos, .spline36, .catmullRom, .mitchell]

    /// Merged taps are fetched by hardware bilinear filtering, whose sub-texel offset has 8 bits: noise, the worst case,
    /// stays within 5e-3 of a float64 convolution at upscaling, 1:1, and downscaling by integer and fractional scales.
    @Test("Separable filters match a float64 convolution", arguments: separable, [(24, 48), (24, 24), (36, 24), (48, 24), (40, 17)])
    func reference(filter: ScalerFilter, sizes: (Int, Int)) throws {
        let (inputSize, outputSize) = sizes
        // Deterministic noise in [0, 1].
        let noise = (0..<inputSize * inputSize).map { Float(($0 * 7919 + 13) % 1009) / 1008 }
        let input = try runner.texture(width: inputSize, height: inputSize) { x, y in
            SIMD4(repeating: noise[y * inputSize + x])
        }
        let image = try runner.run(ScalerNode(filter), input: input, width: outputSize, height: outputSize)
        let taps = (0..<outputSize).map { Self.taps(filter, output: $0, inputSize: inputSize, outputSize: outputSize) }
        var largest = 0.0
        for y in 0..<outputSize {
            for x in 0..<outputSize {
                var sum = 0.0
                var total = 0.0
                for (row, wy) in taps[y] {
                    for (column, wx) in taps[x] {
                        sum += wx * wy * Double(noise[row * inputSize + column])
                        total += wx * wy
                    }
                }
                largest = Swift.max(largest, abs(Double(image[x, y].x) - sum / total))
            }
        }
        #expect(largest < 5e-3, "largest difference \(largest)")
    }

    /// Input texels, clamped to the edge, and weights of output pixel `output` along an axis, as effects_scale sets them.
    static func taps(_ filter: ScalerFilter, output: Int, inputSize: Int, outputSize: Int) -> [(Int, Double)] {
        let radius = Double(filter.radius)
        let scale = Double(inputSize) / Double(outputSize)
        let widening = Swift.min(Swift.max(scale, 1), 16 / radius)
        let support = radius * widening
        let position = (Double(output) + 0.5) * scale - 0.5
        return (Int((position - support).rounded(.down)) + 1...Int((position + support).rounded(.down))).map { texel in
            (Swift.min(Swift.max(texel, 0), inputSize - 1), weight(filter, abs(Double(texel) - position) / widening))
        }
    }

    static func weight(_ filter: ScalerFilter, _ x: Double) -> Double {
        func sinc(_ x: Double) -> Double { x < 1e-8 ? 1 : sin(Double.pi * x) / (Double.pi * x) }
        switch filter {
        case .lanczos:
            return x < 3 ? sinc(x) * sinc(x / 3) : 0
        case .spline36:
            if x < 1 { return ((13.0 / 11 * x - 453.0 / 209) * x - 3.0 / 209) * x + 1 }
            if x < 2 { let lobe = x - 1; return ((-6.0 / 11 * lobe + 270.0 / 209) * lobe - 156.0 / 209) * lobe }
            if x < 3 { let lobe = x - 2; return ((1.0 / 11 * lobe - 45.0 / 209) * lobe + 26.0 / 209) * lobe }
            return 0
        default:
            let (blur, ring) = (Double(filter.cubic.x), Double(filter.cubic.y))
            if x < 1 {
                return ((12 - 9 * blur - 6 * ring) * x * x * x + (-18 + 12 * blur + 6 * ring) * x * x + (6 - 2 * blur)) / 6
            }
            if x < 2 {
                return ((-blur - 6 * ring) * x * x * x + (6 * blur + 30 * ring) * x * x + (-12 * blur - 48 * ring) * x
                    + (8 * blur + 24 * ring)) / 6
            }
            return 0
        }
    }

    @Test("The radial filter is 1 at its center and 0 at its radius and the jinc's first zero")
    func ewaWeights() {
        #expect(ScalerFilter.ewaWeight(0) == 1)
        #expect(abs(ScalerFilter.ewaWeight(ScalerFilter.jincZero1)) < 1e-6)
        #expect(ScalerFilter.ewaWeight(ScalerFilter.jincZero3) == 0)
        #expect(abs(ScalerFilter.jinc(ScalerFilter.jincZero3)) < 1e-6)
    }

    @Test("The output is the scaled size in the input's format")
    func configure() throws {
        let node = try ScalerNode(.lanczos)
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 1920, height: 1080), pixelFormat: .rgba16Float))
        let output = node.configure(input: input, context: NodeContext(
            hook: .scale, nativeSize: input.texture.size, scaledSize: PixelSize(width: 3840, height: 2160)
        )).output
        #expect(output == NodeSpec(texture: TextureSpec(size: PixelSize(width: 3840, height: 2160), pixelFormat: .rgba16Float)))
        #expect(node.descriptor.placement == .display(.scale))
        #expect(node.descriptor.isSampler)
    }
}

/// Largest difference of a component.
func difference(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> Float {
    let delta = a - b
    return Swift.max(delta.max(), -delta.min())
}
