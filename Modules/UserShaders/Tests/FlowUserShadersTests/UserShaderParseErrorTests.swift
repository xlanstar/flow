import FlowUserShaders
import Testing

/// Rejected shaders report the reason and the line.
@Suite("User shader parse errors")
struct UserShaderParseErrorTests {
    static let texture = "//!TEXTURE lut\n//!SIZE 2 1\n//!FORMAT r8\n"
    static let floatMaximum = Double(Float.greatestFiniteMagnitude)

    static let glslCases: [(String, UserShaderParseError)] = [
        ("vec4 hook() {}\n", .init(line: 1, reason: .noDirectives)),
        ("//!HOOK MAIN\n//!FROB 1\n", .init(line: 2, reason: .unknownDirective("FROB"))),
        ("//!FLOW 1\n//!HOOK MAIN\n", .init(line: 1, reason: .unknownDirective("FLOW"))),
        ("\n\n//!HOOK MAIN\n//!SAVE 2X\n", .init(line: 4, reason: .invalidName(directive: "SAVE", name: "2X"))),
        ("//!HOOK MAIN\n//!BIND\n", .init(line: 2, reason: .invalidName(directive: "BIND", name: ""))),
        ("//!HOOK MAIN\n//!WIDTH HOOKED.w *\n", .init(line: 2, reason: .invalidExpression(directive: "WIDTH", .stackUnderflow))),
        ("//!HOOK MAIN\n//!WHEN\n", .init(line: 2, reason: .invalidExpression(directive: "WHEN", .empty))),
        ("//!HOOK MAIN\n//!OFFSET 1\n", .init(line: 2, reason: .invalidArgument(directive: "OFFSET", argument: "1"))),
        ("//!HOOK MAIN\n//!OFFSET 1 2 3\n", .init(line: 2, reason: .invalidArgument(directive: "OFFSET", argument: "1 2 3"))),
        ("//!HOOK MAIN\n//!COMPONENTS 5\n", .init(line: 2, reason: .invalidArgument(directive: "COMPONENTS", argument: "5"))),
        ("//!HOOK MAIN\n//!COMPUTE 8\n", .init(line: 2, reason: .invalidArgument(directive: "COMPUTE", argument: "8"))),
        ("//!HOOK MAIN\n//!COMPUTE 8 8 4\n", .init(line: 2, reason: .invalidArgument(directive: "COMPUTE", argument: "8 8 4"))),
        ("//!HOOK MAIN\n//!COMPUTE 8 0\n", .init(line: 2, reason: .invalidArgument(directive: "COMPUTE", argument: "8 0"))),
        (
            String(repeating: "//!HOOK MAIN\n", count: 17),
            .init(line: 17, reason: .tooMany(directive: "HOOK", limit: 16))
        ),
    ]

    static let resourceCases: [(String, UserShaderParseError)] = [
        ("//!TEXTURE lut\n//!SIZE 1\n00\n", .init(line: 1, reason: .missingFormat)),
        ("//!TEXTURE lut\n//!FORMAT r9\n", .init(line: 2, reason: .unknownFormat("r9"))),
        ("//!TEXTURE lut\n//!FORMAT r8u\n//!FILTER LINEAR\n00\n", .init(line: 1, reason: .unfilterableFormat("r8u"))),
        ("//!TEXTURE lut\n//!FORMAT r8\n//!FILTER CUBIC\n", .init(line: 3, reason: .invalidArgument(directive: "FILTER", argument: "CUBIC"))),
        ("//!TEXTURE lut\n//!FORMAT r8\n//!BORDER WRAP\n", .init(line: 3, reason: .invalidArgument(directive: "BORDER", argument: "WRAP"))),
        ("//!TEXTURE lut\n//!SIZE 1 1 1 1\n", .init(line: 2, reason: .invalidArgument(directive: "SIZE", argument: "1 1 1 1"))),
        ("//!TEXTURE lut\n//!SIZE 0 4\n", .init(line: 2, reason: .invalidArgument(directive: "SIZE", argument: "0 4"))),
        ("//!TEXTURE lut\n//!SIZE 65537\n", .init(line: 2, reason: .invalidArgument(directive: "SIZE", argument: "65537"))),
        (texture + "0g00\n", .init(line: 4, reason: .invalidData)),
        (texture + "000\n", .init(line: 4, reason: .invalidData)),
        (texture + "00\n", .init(line: 4, reason: .dataSizeMismatch(expected: 2, actual: 1))),
        (texture + "\n", .init(line: 4, reason: .dataSizeMismatch(expected: 2, actual: 0))),
        (texture + "0000\n//!HOOK MAIN\n//!TEXTURE lut\n", .init(line: 6, reason: .unknownDirective("TEXTURE"))),
        (texture + "0000\n\n" + texture + "0000\n", .init(line: 6, reason: .duplicateName("lut"))),
        ("//!TEXTURE lut\n//!FORMAT r8\n//!STORAGE\n//!HOOK MAIN\n", .init(line: 4, reason: .unknownDirective("HOOK"))),
        ("//!BUFFER b\n//!VAR vec5 x\n", .init(line: 2, reason: .invalidArgument(directive: "VAR", argument: "vec5 x"))),
        ("//!BUFFER b\n//!VAR float x[0]\n", .init(line: 2, reason: .invalidArgument(directive: "VAR", argument: "float x[0]"))),
        ("//!BUFFER b\n//!VAR float x[2\n", .init(line: 2, reason: .invalidArgument(directive: "VAR", argument: "float x[2"))),
        ("//!BUFFER b\n//!VAR float 1x\n", .init(line: 2, reason: .invalidName(directive: "VAR", name: "1x"))),
        ("//!BUFFER b\n//!VAR float x\nzz\n", .init(line: 3, reason: .invalidData)),
    ]

    static let parameterCases: [(String, UserShaderParseError)] = [
        ("//!PARAM p\n0.5\n", .init(line: 1, reason: .missingParameterType)),
        ("//!PARAM p\n//!TYPE double\n", .init(line: 2, reason: .invalidArgument(directive: "TYPE", argument: "double"))),
        ("//!PARAM p\n//!TYPE DEFINE int\n", .init(line: 2, reason: .invalidArgument(directive: "TYPE", argument: "DEFINE int"))),
        ("//!PARAM p\n//!TYPE ENUM float\n", .init(line: 2, reason: .invalidArgument(directive: "TYPE", argument: "ENUM float"))),
        ("//!PARAM p\n//!TYPE int\n0.5\n", .init(line: 3, reason: .invalidValue("0.5"))),
        ("//!PARAM p\n//!TYPE uint\n-1\n", .init(line: 3, reason: .invalidValue("-1"))),
        ("//!PARAM p\n//!TYPE float\n1 2\n", .init(line: 3, reason: .invalidValue("1 2"))),
        ("//!PARAM p\n//!TYPE float\n//!MINIMUM low\n", .init(line: 3, reason: .invalidValue("low"))),
        ("//!PARAM p\n//!TYPE float\n1e39\n", .init(line: 3, reason: .invalidValue("1e39"))),
        ("//!PARAM p\n//!TYPE float\n//!MINIMUM 2\n//!MAXIMUM 1\n", .init(line: 1, reason: .invalidRange(minimum: 2, maximum: 1))),
        ("//!PARAM p\n//!TYPE float\n//!MAXIMUM 1\n2\n", .init(line: 4, reason: .valueOutOfRange(value: 2, minimum: -floatMaximum, maximum: 1))),
        ("//!PARAM p\n//!TYPE int\n//!MINIMUM 1\n", .init(line: 4, reason: .valueOutOfRange(value: 0, minimum: 1, maximum: 2_147_483_647))),
        ("//!PARAM p\n//!TYPE ENUM int\n\n", .init(line: 3, reason: .emptyChoices)),
        ("//!PARAM p\n//!TYPE ENUM int\nfast\nvery slow\n", .init(line: 4, reason: .invalidName(directive: "PARAM", name: "very slow"))),
        ("//!PARAM p\n//!TYPE ENUM int\nfast\nfast\n", .init(line: 1, reason: .duplicateName("fast"))),
        ("//!PARAM p\n//!TYPE int\n\n//!PARAM p\n//!TYPE int\n", .init(line: 4, reason: .duplicateName("p"))),
        ("//!PARAM p\n//!TYPE int\n//!HOOK MAIN\n", .init(line: 3, reason: .unknownDirective("HOOK"))),
    ]

    static let metalCases: [(String, UserShaderParseError)] = [
        ("//!HOOK MAIN\n", .init(line: 1, reason: .missingFlowVersion)),
        ("// MSL\n//!HOOK MAIN\n//!FLOW 1\n", .init(line: 2, reason: .missingFlowVersion)),
        ("//!FLOW one\n//!HOOK MAIN\n", .init(line: 1, reason: .invalidFlowVersion("one"))),
        ("//!FLOW 0\n//!HOOK MAIN\n", .init(line: 1, reason: .invalidFlowVersion("0"))),
        ("//!FLOW 1\n//!HOOK MAIN\n//!FLOW 1\n", .init(line: 3, reason: .unknownDirective("FLOW"))),
    ]

    @Test("GLSL", arguments: glslCases)
    func glsl(source: String, error: UserShaderParseError) {
        #expect(throws: error) { try UserShader(parsing: source, language: .glsl) }
    }

    @Test("Textures and buffers", arguments: resourceCases)
    func resources(source: String, error: UserShaderParseError) {
        #expect(throws: error) { try UserShader(parsing: source, language: .glsl) }
    }

    @Test("Parameters", arguments: parameterCases)
    func parameters(source: String, error: UserShaderParseError) {
        #expect(throws: error) { try UserShader(parsing: source, language: .glsl) }
    }

    @Test("Metal", arguments: metalCases)
    func metal(source: String, error: UserShaderParseError) {
        #expect(throws: error) { try UserShader(parsing: source, language: .metal) }
    }

    @Test("Descriptions name the line")
    func descriptions() {
        let error = UserShaderParseError(line: 7, reason: .unknownDirective("FROB"))
        #expect(error.description == "line 7: unknown directive //!FROB")
    }
}
