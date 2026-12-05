extension UserShaderBuffer {
    /// Bytes of its block as libplacebo lays it out, up to the end of the last variable: std140 for a uniform block,
    /// std430 for a storage block; what a non-empty `data` must hold.
    var length: Int {
        var end = 0
        for variable in variables {
            let layout = variable.layout(std140: !isStorage)
            end = Self.roundUp(end, to: layout.alignment) + layout.size
        }
        return end
    }

    /// GLSL declarations of its variables, one per line, in order.
    var memberDeclarations: [String] {
        variables.map { variable in
            "\(variable.type.glslName) \(variable.name)" + (variable.arrayCount.map { "[\($0)]" } ?? "") + ";"
        }
    }

    static func roundUp(_ value: Int, to alignment: Int) -> Int {
        (value + alignment - 1) / alignment * alignment
    }
}

extension UserShaderBuffer.Variable {
    /// Base alignment and size in a block; std140 rounds an array's alignment, and so its stride, up to 16.
    func layout(std140: Bool) -> (alignment: Int, size: Int) {
        let element = type.layout(std140: std140)
        guard let arrayCount else { return element }
        let alignment = std140 ? UserShaderBuffer.roundUp(element.alignment, to: 16) : element.alignment
        return (alignment, UserShaderBuffer.roundUp(element.size, to: alignment) * arrayCount)
    }
}

extension UserShaderVariableType {
    /// Base alignment and size in a block: a `vec3` aligns as a `vec4`; a matrix is an array of its column vectors,
    /// which std140 pads to 16 bytes each.
    func layout(std140: Bool) -> (alignment: Int, size: Int) {
        let vectorAlignment = rows == 3 ? 16 : 4 * rows
        guard columns > 1 else { return (vectorAlignment, 4 * rows) }
        let stride = std140 ? 16 : vectorAlignment
        return (stride, stride * columns)
    }
}
