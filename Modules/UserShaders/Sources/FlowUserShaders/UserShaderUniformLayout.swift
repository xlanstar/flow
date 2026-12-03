import FlowMetal

/// Where a pass's per-frame constants go in its `Metal4NodePass.uniforms`, the same in GLSL's std140 and in MSL:
/// `FlowFrameInfo`, then each binding's coordinate shift two to a `vec4`, its multiplier four to a `vec4`, then the
/// uniform `//!PARAM`s as 4-byte scalars (docs/architecture/modules.md#usershaders).
struct UserShaderUniformLayout: Sendable, Equatable, Codable {
    /// Textures bound, in `UserShader.bindings(of:)` order.
    let bindingCount: Int
    /// Names of the `variable` and `dynamic` parameters, in declaration order.
    let parameters: [String]

    static let frameInfoLength = Metal4NodePass.frameInfoLength

    var shiftVectors: Int { (bindingCount + 1) / 2 }
    var multiplierVectors: Int { (bindingCount + 3) / 4 }
    var shiftsOffset: Int { Self.frameInfoLength }
    var multipliersOffset: Int { shiftsOffset + 16 * shiftVectors }
    var parametersOffset: Int { multipliersOffset + 16 * multiplierVectors }
    /// Bytes written each frame; must fit `Metal4NodePass.uniformLength`.
    var length: Int { parametersOffset + 4 * parameters.count }

    /// Byte offset of binding `index`'s shift (`vec2`).
    func shiftOffset(_ index: Int) -> Int {
        shiftsOffset + 16 * (index / 2) + 8 * (index % 2)
    }

    /// Byte offset of binding `index`'s multiplier (`float`).
    func multiplierOffset(_ index: Int) -> Int {
        multipliersOffset + 16 * (index / 4) + 4 * (index % 4)
    }

    /// Byte offset of uniform parameter `index`.
    func parameterOffset(_ index: Int) -> Int {
        parametersOffset + 4 * index
    }

    /// The members after `FlowFrameInfo`, as both languages declare them: `vec4`/`float4` arrays, then scalars.
    func members(vector: String, scalar: (String) -> String) -> [String] {
        var lines: [String] = []
        if shiftVectors > 0 { lines.append("\(vector) flow_shifts[\(shiftVectors)];") }
        if multiplierVectors > 0 { lines.append("\(vector) flow_muls[\(multiplierVectors)];") }
        for name in parameters {
            lines.append("\(scalar(name)) flow_param_\(name);")
        }
        return lines
    }

    /// GLSL and MSL expressions of binding `index`'s shift and multiplier, read from `prefix` (the block's members).
    func shift(_ index: Int, prefix: String) -> String {
        "\(prefix)flow_shifts[\(index / 2)].\(index % 2 == 0 ? "xy" : "zw")"
    }

    func multiplier(_ index: Int, prefix: String) -> String {
        "\(prefix)flow_muls[\(index / 4)].\(["x", "y", "z", "w"][index % 4])"
    }
}
