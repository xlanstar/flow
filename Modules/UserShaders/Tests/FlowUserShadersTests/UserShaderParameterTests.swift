import FlowPlayerAPI
import FlowUserShaders
import Testing

/// `//!PARAM`: parsing, the node parameter it becomes, and the values `render.user-shader-opts` sets.
@Suite("User shader parameters")
struct UserShaderParameterTests {
    let shader: UserShader

    init() throws {
        shader = try UserShader(parsing: ShaderCorpus.parameters, language: .glsl)
    }

    func parameter(_ name: String) throws -> UserShaderParameter {
        try #require(shader.parameters.first { $0.name == name })
    }

    @Test("Each type and mode")
    func parsing() throws {
        #expect(shader.parameters.map(\.name) == ["strength", "mode", "taps", "radius", "seed"])
        #expect(try parameter("strength") == UserShaderParameter(
            name: "strength", title: "Sharpening strength", type: .float, minimum: 0, maximum: 2, defaultValue: 0.5
        ))
        #expect(try parameter("mode") == UserShaderParameter(
            name: "mode", type: .int, minimum: 0, maximum: 1, defaultValue: 0, choices: ["fast", "quality"]
        ))
        #expect(try parameter("taps") == UserShaderParameter(name: "taps", type: .int, mode: .define, minimum: 2, maximum: 8, defaultValue: 4))
        #expect(try parameter("radius") == UserShaderParameter(name: "radius", type: .uint, mode: .constant, minimum: 0, maximum: 4, defaultValue: 2))
        #expect(try parameter("seed") == UserShaderParameter(
            name: "seed", type: .int, mode: .dynamic, minimum: -2_147_483_648, maximum: 2_147_483_647, defaultValue: -3
        ))
    }

    @Test("An ENUM DEFINE, and a float with no bounds or body")
    func defaults() throws {
        let source = "//!PARAM kernel\n//!TYPE ENUM DEFINE\nbox\ngauss\n\n//!PARAM gain\n//!TYPE float\n"
        let shader = try UserShader(parsing: source, language: .glsl)
        #expect(shader.parameters[0].mode == .define && shader.parameters[0].choices == ["box", "gauss"])
        let maximum = Double(Float.greatestFiniteMagnitude)
        #expect(shader.parameters[1] == UserShaderParameter(name: "gain", type: .float, minimum: -maximum, maximum: maximum, defaultValue: 0))
        // Finite, so the range can be encoded as JSON for render.node-types.
        #expect(shader.parameters[1].nodeParameter.kind == .number(-maximum...maximum, isInteger: false))
    }

    @Test("WHEN reads parameters and ENUM choices")
    func variables() throws {
        let pass = shader.passes[0]
        #expect(pass.references.contains(.variable("mode")) && pass.references.contains(.variable("strength")))
        let resolve = { (values: [String: Double]) in
            { (reference: UserShaderExpression.Reference) -> Double? in
                if case .variable(let name) = reference { shader.variable(name, parameterValues: values) } else { nil }
            }
        }
        #expect(try !pass.isEnabled(resolve([:])))
        #expect(try pass.isEnabled(resolve(["mode": 1])))
        #expect(try !pass.isEnabled(resolve(["mode": 1, "strength": 0])))
        #expect(shader.variable("quality") == 1)
        #expect(shader.variable("strength", parameterValues: ["strength": 9]) == 2)
        #expect(shader.variable("taps", parameterValues: ["taps": .nan]) == 4)
        #expect(shader.variable("taps") == 4)
        #expect(shader.variable("HOOKED") == nil)
    }

    @Test("Node parameters")
    func nodeParameters() throws {
        #expect(try parameter("strength").nodeParameter == UserShaderNodeParameter(
            name: "strength", title: "Sharpening strength", kind: .number(0...2, isInteger: false), defaultValue: .double(0.5)
        ))
        #expect(try parameter("mode").nodeParameter == UserShaderNodeParameter(
            name: "mode", title: "mode", kind: .choice(["fast", "quality"]), defaultValue: .string("fast")
        ))
        #expect(try parameter("taps").nodeParameter.kind == .number(2...8, isInteger: true))
        #expect(try parameter("radius").nodeParameter.defaultValue == .int(2))
    }

    @Test(
        "Option values are normalized",
        arguments: [
            ("strength", PropertyValue.double(1.25), 1.25),
            ("strength", .int(1), 1),
            ("strength", .double(9), 2),
            ("strength", .double(.nan), 0.5),
            ("strength", .string("high"), 0.5),
            ("strength", nil, 0.5),
            ("mode", .string("quality"), 1),
            ("mode", .int(1), 1),
            ("mode", .string("slow"), 0),
            ("taps", .double(5.6), 6),
            ("taps", .int(1), 2),
            ("radius", .int(-1), 0),
            ("seed", .double(.infinity), 2_147_483_647),
        ]
    )
    func values(name: String, property: PropertyValue?, value: Double) throws {
        #expect(try parameter(name).value(property) == value)
    }
}
