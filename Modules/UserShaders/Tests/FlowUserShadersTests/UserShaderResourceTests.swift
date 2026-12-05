@testable import FlowUserShaders
import FlowMetal
import FlowModuleAPI
import Foundation
import Testing

/// `//!BUFFER`s and storage `//!TEXTURE`s: bound by name, laid out as libplacebo lays them out, and carried across
/// passes and frames (docs/architecture/modules.md#usershaders).
@Suite("User shader buffers and storage", .requiresMetal4)
struct UserShaderResourceTests {
    let runner: ShaderRunner

    init() throws {
        runner = try ShaderRunner()
    }

    /// `length` bytes of zeros with `values` as little-endian 32-bit floats at their byte offsets, as hex.
    static func hex(length: Int, _ values: [Int: Float]) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        for (offset, value) in values {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { bytes.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    @Test("A uniform BUFFER is std140, its variables in scope by name")
    func uniformBuffer() async throws {
        // std140: tint at 16, the array's elements and the matrix's columns 16 bytes apart.
        let data = Self.hex(length: 96, [0: 2, 16: 0.25, 20: 0.5, 24: 0.75, 32: 0.125, 48: 1, 64: 0.5, 68: 0.25, 80: 3, 84: 4])
        let node = try await #require(runner.nodes("""
        //!BUFFER PARAMS
        //!VAR float gain
        //!VAR vec3 tint
        //!VAR float weights[2]
        //!VAR mat2 rotate
        \(data)

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND PARAMS
        vec4 hook() {
            return vec4(gain * tint.x, tint.y + weights[0], tint.z * weights[1], (rotate * vec2(1.0)).y);
        }
        """).first)
        #expect(node.descriptor.bindings.isEmpty, "BUFFERs are the shader's own")
        #expect(node.residencySet != nil)
        #expect(!node.bindsStorage, "nothing writes a uniform BUFFER: no barrier")
        let image = try runner.run(node, input: runner.texture(width: 2, height: 2))
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(0.5, 0.625, 0.75, 4.25)) }, "\(image.pixels)")
    }

    @Test("A storage BUFFER is std430 and keeps what passes write across passes and frames")
    func storageBuffer() async throws {
        // std430: the array right after the uint.
        let data = Self.hex(length: 12, [4: 0.25, 8: 0.5])
        let nodes = try await runner.nodes("""
        //!BUFFER STATE
        //!VAR uint frames
        //!VAR float weights[2]
        //!STORAGE
        \(data)

        //!HOOK MAIN
        //!BIND STATE
        //!WIDTH 1
        //!HEIGHT 1
        //!SAVE COUNTER
        //!COMPUTE 1 1
        void hook() {
            frames += 1u;
            weights[1] += weights[0];
            imageStore(out_image, ivec2(0), vec4(0.0));
        }

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND STATE
        vec4 hook() {
            return vec4(float(frames), weights[0], weights[1], HOOKED_tex(HOOKED_pos).a);
        }
        """)
        try #require(nodes.count == 2)
        #expect(nodes.map(\.bindsStorage) == [true, true])
        let input = try runner.texture(width: 2, height: 2) { _, _ in SIMD4(0, 0, 0, 1) }
        for frame in 1...2 {
            _ = try runner.run(nodes[0], input: input)
            let image = try runner.run(nodes[1], input: input)
            let expected = SIMD4(Float(frame), 0.25, 0.5 + 0.25 * Float(frame), 1)
            #expect(image.pixels.allSatisfy { isClose($0, expected) }, "frame \(frame): \(image.pixels)")
        }
    }

    /// Each pixel adds its input to its texel of the file's data, so a second frame adds it again.
    @Test("A storage TEXTURE starts from its data and keeps what passes store across frames", arguments: UserShaderLanguage.allCases)
    func storageTexture(language: UserShaderLanguage) async throws {
        let body = switch language {
        case .glsl: """
            vec4 hook() {
                ivec2 at = ivec2(HOOKED_pos * HOOKED_size);
                float total = imageLoad(ACC, at).x + HOOKED_tex(HOOKED_pos).x;
                imageStore(ACC, at, vec4(total));
                return vec4(total, 0.0, 0.0, 1.0);
            }
            """
        case .metal: """
            vec4 hook() {
                uint2 at = uint2(HOOKED_pos * HOOKED_size);
                float total = ACC.read(at).x + HOOKED_tex(HOOKED_pos).x;
                ACC.write(float4(total), at);
                return vec4(total, 0.0, 0.0, 1.0);
            }
            """
        }
        let flow = language == .metal ? "//!FLOW \(Metal4ShaderABI.major)\n" : ""
        let node = try await #require(runner.nodes(flow + """
        //!TEXTURE ACC
        //!SIZE 2 2
        //!FORMAT r32f
        //!STORAGE
        \(Self.hex(length: 16, [0: 1, 4: 2, 8: 3, 12: 4]))

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND ACC
        \(body)
        """, language).first)
        #expect(node.bindsStorage)
        let input = try runner.texture(width: 2, height: 2) { _, _ in SIMD4(0.5, 0, 0, 1) }
        for frame in 1...2 {
            let image = try runner.run(node, input: input)
            for y in 0..<2 {
                for x in 0..<2 {
                    let expected = Float(1 + x + 2 * y) + 0.5 * Float(frame)
                    #expect(isClose(image[x, y], SIMD4(expected, 0, 0, 1)), "frame \(frame) (\(x), \(y))")
                }
            }
        }
    }

    @Test("A 1D integer storage TEXTURE without data starts as zeros; a later pass loads what one stored")
    func integerStorageTexture() async throws {
        let nodes = try await runner.nodes("""
        //!TEXTURE IDS
        //!SIZE 4
        //!FORMAT r32u
        //!STORAGE

        //!HOOK MAIN
        //!BIND IDS
        //!WIDTH 1
        //!HEIGHT 1
        //!SAVE STORED
        //!COMPUTE 1 1
        void hook() {
            imageStore(IDS, 2, uvec4(7u));
            imageStore(out_image, ivec2(0), vec4(0.0));
        }

        //!HOOK MAIN
        //!BIND IDS
        vec4 hook() {
            return vec4(float(imageLoad(IDS, 1).x), float(imageLoad(IDS, 2).x), 0.0, 1.0);
        }
        """)
        try #require(nodes.count == 2)
        let input = try runner.texture(width: 2, height: 2)
        _ = try runner.run(nodes[0], input: input)
        let image = try runner.run(nodes[1], input: input)
        #expect(image.pixels.allSatisfy { isClose($0, SIMD4(0, 7, 0, 1)) }, "\(image.pixels)")
    }

    @Test("A pass that binds storage it never reads waits for no other")
    func unreadStorage() async throws {
        let node = try await #require(runner.nodes("""
        //!BUFFER STATE
        //!VAR float value
        //!STORAGE

        //!HOOK MAIN
        //!BIND HOOKED
        //!BIND STATE
        vec4 hook() { return HOOKED_tex(HOOKED_pos); }
        """).first)
        #expect(node.program.buffers == [nil, nil])
        #expect(!node.bindsStorage)
    }
}
