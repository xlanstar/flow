@testable import FlowEffects
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Metal
import Testing

/// CAS-style sharpening against edges with known shape (docs/architecture/modules.md#effects).
@Suite("Sharpen node", .requiresMetal4)
struct SharpenNodeTests {
    let runner: NodeRunner

    init() throws {
        runner = try NodeRunner()
    }

    func context(strength: Int?) -> NodeContext {
        NodeContext(
            hook: .scaled,
            sourceSize: PixelSize(width: 16, height: 16),
            scaledSize: PixelSize(width: 16, height: 16),
            properties: strength.map { ["render.sharpen": .int($0)] } ?? [:]
        )
    }

    /// Runs a node configured at `strength` on `input`, with the state of that plan.
    func run(strength: Int, input: any MTLTexture, width: Int, height: Int) throws -> NodeRunner.Image {
        let node = try SharpenNode()
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: width, height: height), pixelFormat: .rgba16Float))
        let textures = try node.configure(input: spec, context: context(strength: strength))
        #expect(textures.output == spec && textures.scratch.isEmpty)
        return try runner.run(node, state: textures.state, input: input, width: width, height: height)
    }

    @Test("0 or missing leaves the node out")
    func off() throws {
        let node = try SharpenNode()
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 16, height: 16), pixelFormat: .rgba16Float))
        #expect(throws: (any Error).self) { try node.configure(input: input, context: context(strength: 0)) }
        #expect(throws: (any Error).self) { try node.configure(input: input, context: context(strength: nil)) }
    }

    @Test("A flat picture stays flat")
    func flat() throws {
        let color = SIMD4<Float>(0.2, 0.5, 0.8, 1)
        let input = try runner.texture(width: 16, height: 16) { _, _ in color }
        let image = try run(strength: 100, input: input, width: 16, height: 16)
        #expect(image.pixels.allSatisfy { difference($0, color) < 1e-5 })
    }

    /// A soft edge gets steeper, more so at a higher strength, and stays within black and white.
    @Test("Edges steepen with the strength, without leaving the range")
    func edge() throws {
        let ramp: [Float] = [0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.35, 0.5, 0.65, 0.8, 0.8, 0.8, 0.8, 0.8, 0.8, 0.8]
        let input = try runner.texture(width: 16, height: 4) { x, _ in SIMD4(ramp[x], ramp[x], ramp[x], 1) }
        let soft = try run(strength: 1, input: input, width: 16, height: 4)
        let sharp = try run(strength: 100, input: input, width: 16, height: 4)
        // At the ramp's corners the lower side darkens and the upper side brightens.
        #expect(soft[5, 2].x < 0.2 && soft[9, 2].x > 0.8)
        #expect(sharp[5, 2].x < soft[5, 2].x && sharp[9, 2].x > soft[9, 2].x)
        #expect(sharp.pixels.allSatisfy { $0.x >= 0 && $0.x <= 1 && $0.w == 1 })
        // The middle of a straight ramp has no curvature to sharpen.
        #expect(abs(sharp[7, 2].x - 0.5) < 1e-4)
    }

    /// Every pixel, the borders' too, where the 3×3 taps past the edge repeat the edge texel.
    @Test("Matches CAS with taps clamped to the edge")
    func reference() throws {
        let (width, height) = (9, 7)
        let value = { (x: Int, y: Int, channel: Int) -> Float in Float((x * 7 + y * 13 + channel * 5) % 11) / 10 }
        let input = try runner.texture(width: width, height: height) { x, y in SIMD4(value(x, y, 0), value(x, y, 1), value(x, y, 2), 1) }
        let strength = 60
        let image = try run(strength: strength, input: input, width: width, height: height)
        let peak = SharpenNode.peak(strength: strength)
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<3 {
                    let at = { (dx: Int, dy: Int) in
                        value(min(max(x + dx, 0), width - 1), min(max(y + dy, 0), height - 1), channel)
                    }
                    let center = at(0, 0)
                    let cross = [at(0, -1), at(-1, 0), at(1, 0), at(0, 1)]
                    let corners = [at(-1, -1), at(1, -1), at(-1, 1), at(1, 1)]
                    let crossMin = cross.reduce(center, min), crossMax = cross.reduce(center, max)
                    let lo = min(max(crossMin + corners.reduce(crossMin, min), 0), 1)
                    let hi = min(max(crossMax + corners.reduce(crossMax, max), 0), 2)
                    let weight = min(max(min(lo, 2 - hi) / max(hi, 1e-5), 0), 1).squareRoot() * peak
                    let expected = (cross.reduce(0, +) * weight + center) / (1 + 4 * weight)
                    #expect(abs(image[x, y][channel] - expected) < 1e-5, "(\(x), \(y)) channel \(channel)")
                }
            }
        }
    }

    /// Each plan's state holds its own strength: a pipeline of the plan before keeps drawing with its own.
    @Test("Each configure's state keeps its strength")
    func stateOfEachPlan() throws {
        let node = try SharpenNode()
        let input = NodeSpec(texture: TextureSpec(size: PixelSize(width: 16, height: 16), pixelFormat: .rgba16Float))
        let soft = try #require(node.configure(input: input, context: context(strength: 1)).state as? SharpenNode.State)
        let sharp = try #require(node.configure(input: input, context: context(strength: 100)).state as? SharpenNode.State)
        #expect(soft.peak == SharpenNode.peak(strength: 1) && sharp.peak == SharpenNode.peak(strength: 100))
    }

    @Test("The strength maps to CAS's lobe")
    func peak() {
        #expect(SharpenNode.peak(strength: 0) == -1.0 / 8)
        #expect(SharpenNode.peak(strength: 100) == -1.0 / 5)
    }
}
