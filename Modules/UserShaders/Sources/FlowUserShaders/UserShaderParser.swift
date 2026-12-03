/// Reads `//!` blocks the way libplacebo's mpv shader parser does (behavior only): each block is a run of directive
/// lines followed by its body, up to the next line that starts with `//!`; text before the first directive is ignored.
struct UserShaderParser {
    /// A `//!NAME argument` line.
    struct Directive {
        var name: String
        var argument: String
        var line: Int
    }

    /// libplacebo's `SHADER_MAX_HOOKS` and `SHADER_MAX_BINDS`.
    static let maxHooks = 16
    static let maxBindings = 16

    private let lines: [Substring]
    /// The next line to read.
    private var index = 0
    /// Names of textures, buffers, parameters, and choices: all are in scope in every pass.
    private var declaredNames: Set<String> = []

    init(_ source: String) {
        lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    }

    mutating func parse(language: UserShaderLanguage) throws(UserShaderParseError) -> UserShader {
        guard let first = lines.indices.first(where: { directive(at: $0) != nil }) else {
            throw UserShaderParseError(line: 1, reason: .noDirectives)
        }
        index = first
        var shader = UserShader(language: language)
        if language == .metal { shader.flowMajorVersion = try flowVersion() }
        while let header = directive(at: index) {
            switch header.name {
            case "TEXTURE":
                let texture = try texture()
                try declare(texture.name, line: header.line)
                shader.textures.append(texture)
            case "BUFFER":
                let buffer = try buffer()
                try declare(buffer.name, line: header.line)
                shader.buffers.append(buffer)
            case "PARAM":
                let parameter = try parameter()
                for name in [parameter.name] + parameter.choices {
                    try declare(name, line: header.line)
                }
                shader.parameters.append(parameter)
            default:
                try shader.passes.append(pass())
            }
        }
        return shader
    }

    private mutating func declare(_ name: String, line: Int) throws(UserShaderParseError) {
        guard declaredNames.insert(name).inserted else { throw UserShaderParseError(line: line, reason: .duplicateName(name)) }
    }

    /// `.metal`: `//!FLOW <major>` as the file's first directive, then the blocks; text between them is ignored like
    /// text before the first directive.
    private mutating func flowVersion() throws(UserShaderParseError) -> Int {
        guard let header = directive(at: index), header.name == "FLOW" else {
            throw UserShaderParseError(line: index + 1, reason: .missingFlowVersion)
        }
        guard let major = Int(header.argument), major > 0 else {
            throw UserShaderParseError(line: header.line, reason: .invalidFlowVersion(header.argument))
        }
        index += 1
        _ = body()
        return major
    }

    // MARK: Lines

    private func directive(at index: Int) -> Directive? {
        guard lines.indices.contains(index) else { return nil }
        let line = lines[index].trimmed
        guard line.hasPrefix("//!") else { return nil }
        let text = line.dropFirst(3)
        let name = text.prefix { !$0.isWhitespace }
        return Directive(name: String(name), argument: String(text.dropFirst(name.count).trimmed), line: index + 1)
    }

    /// A block's directive lines, up to the first line that is not one.
    private mutating func headers() -> [Directive] {
        var headers: [Directive] = []
        while let header = directive(at: index) {
            headers.append(header)
            index += 1
        }
        return headers
    }

    /// The lines up to the next directive, and the first one's 1-based number.
    private mutating func body() -> (text: String, line: Int) {
        let start = index
        while lines.indices.contains(index), directive(at: index) == nil {
            index += 1
        }
        return (lines[start..<index].joined(separator: "\n"), start + 1)
    }

    // MARK: Passes

    private mutating func pass() throws(UserShaderParseError) -> UserShaderPass {
        var pass = UserShaderPass()
        for header in headers() {
            switch header.name {
            case "HOOK":
                guard pass.hooks.count < Self.maxHooks else {
                    throw header.error(.tooMany(directive: header.name, limit: Self.maxHooks))
                }
                try pass.hooks.append(header.identifier())
            case "BIND":
                guard pass.bindings.count < Self.maxBindings else {
                    throw header.error(.tooMany(directive: header.name, limit: Self.maxBindings))
                }
                try pass.bindings.append(header.identifier())
            case "SAVE": pass.savedTexture = try header.identifier()
            case "DESC": pass.title = header.argument.isEmpty ? nil : header.argument
            case "WIDTH": pass.width = try header.expression()
            case "HEIGHT": pass.height = try header.expression()
            case "WHEN": pass.condition = try header.expression()
            case "OFFSET": pass.offset = try header.offset()
            case "COMPONENTS":
                guard let components = Int(header.argument), (1...4).contains(components) else { throw header.invalidArgument }
                pass.components = components
            case "COMPUTE": pass.compute = try header.computeSize()
            default: throw header.error(.unknownDirective(header.name))
            }
        }
        (pass.body, pass.bodyLine) = body()
        return pass
    }

    // MARK: Textures and buffers

    private mutating func texture() throws(UserShaderParseError) -> UserShaderTexture {
        let start = index + 1
        var name = ""
        var size = [1, 1]
        var format: (value: UserShaderTextureFormat, name: String)?
        var filter = UserShaderTexture.Filter.nearest
        var border = UserShaderTexture.Border.clamp
        var isStorage = false
        for header in headers() {
            switch header.name {
            case "TEXTURE": name = try header.identifier()
            case "SIZE": size = try header.size()
            case "FORMAT":
                guard let value = UserShaderTextureFormat(name: header.argument) else { throw header.error(.unknownFormat(header.argument)) }
                format = (value, header.argument)
            case "FILTER": filter = try header.keyword()
            case "BORDER": border = try header.keyword()
            case "STORAGE": isStorage = true
            default: throw header.error(.unknownDirective(header.name))
            }
        }
        guard let format else { throw UserShaderParseError(line: start, reason: .missingFormat) }
        if filter == .linear, !format.value.isFilterable {
            throw UserShaderParseError(line: start, reason: .unfilterableFormat(format.name))
        }
        let (text, line) = body()
        let data = try Self.bytes(text, line: line)
        let expected = size.reduce(format.value.bytesPerTexel, *)
        if !(data.isEmpty && isStorage), data.count != expected {
            throw UserShaderParseError(line: line, reason: .dataSizeMismatch(expected: expected, actual: data.count))
        }
        return UserShaderTexture(name: name, size: size, format: format.value, filter: filter, border: border, isStorage: isStorage, data: data)
    }

    private mutating func buffer() throws(UserShaderParseError) -> UserShaderBuffer {
        var buffer = UserShaderBuffer(name: "")
        for header in headers() {
            switch header.name {
            case "BUFFER": buffer.name = try header.identifier()
            case "STORAGE": buffer.isStorage = true
            case "VAR": try buffer.variables.append(header.variable())
            default: throw header.error(.unknownDirective(header.name))
            }
        }
        let (text, line) = body()
        buffer.data = try Self.bytes(text, line: line)
        return buffer
    }

    /// Hexadecimal bytes; whitespace anywhere is ignored.
    private static func bytes(_ text: String, line: Int) throws(UserShaderParseError) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count / 2)
        var high: UInt8?
        for character in text.utf8 {
            let value: UInt8
            switch character {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): value = character - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): value = character - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): value = character - UInt8(ascii: "A") + 10
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"): continue
            default: throw UserShaderParseError(line: line, reason: .invalidData)
            }
            if let first = high {
                bytes.append(first << 4 | value)
                high = nil
            } else {
                high = value
            }
        }
        guard high == nil else { throw UserShaderParseError(line: line, reason: .invalidData) }
        return bytes
    }

    // MARK: Parameters

    private mutating func parameter() throws(UserShaderParseError) -> UserShaderParameter {
        let start = index + 1
        var name = ""
        var title: String?
        var type: Directive.ParameterType?
        var minimum: Directive?
        var maximum: Directive?
        for header in headers() {
            switch header.name {
            case "PARAM": name = try header.identifier()
            case "DESC": title = header.argument.isEmpty ? nil : header.argument
            case "TYPE": type = try header.parameterType()
            case "MINIMUM": minimum = header
            case "MAXIMUM": maximum = header
            default: throw header.error(.unknownDirective(header.name))
            }
        }
        guard let type else { throw UserShaderParseError(line: start, reason: .missingParameterType) }
        let (text, line) = body()
        var parameter = UserShaderParameter(name: name, title: title, type: type.value, mode: type.mode, minimum: 0, maximum: 0, defaultValue: 0)
        // libplacebo ignores MINIMUM and MAXIMUM for ENUM: the range is the choices'.
        if type.isEnum {
            parameter.choices = try Self.choices(text, line: line)
            parameter.maximum = Double(parameter.choices.count - 1)
            return parameter
        }
        parameter.minimum = try minimum?.value(of: type.value) ?? type.value.range.lowerBound
        parameter.maximum = try maximum?.value(of: type.value) ?? type.value.range.upperBound
        guard parameter.minimum <= parameter.maximum else {
            throw UserShaderParseError(line: start, reason: .invalidRange(minimum: parameter.minimum, maximum: parameter.maximum))
        }
        parameter.defaultValue = try Self.defaultValue(text, line: line, of: parameter)
        return parameter
    }

    /// The body's value; 0 when empty, as libplacebo.
    private static func defaultValue(_ text: String, line: Int, of parameter: UserShaderParameter) throws(UserShaderParseError) -> Double {
        let text = text[...].trimmed
        var value = 0.0
        if !text.isEmpty {
            guard let parsed = parameter.type.parse(text) else { throw UserShaderParseError(line: line, reason: .invalidValue(String(text))) }
            value = parsed
        }
        guard (parameter.minimum...parameter.maximum).contains(value) else {
            throw UserShaderParseError(line: line, reason: .valueOutOfRange(value: value, minimum: parameter.minimum, maximum: parameter.maximum))
        }
        return value
    }

    /// `ENUM` names, one per line.
    private static func choices(_ text: String, line: Int) throws(UserShaderParseError) -> [String] {
        var choices: [String] = []
        for (offset, choice) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let name = choice.trimmed
            guard !name.isEmpty else { continue }
            guard name.isIdentifier else {
                throw UserShaderParseError(line: line + offset, reason: .invalidName(directive: "PARAM", name: String(name)))
            }
            choices.append(String(name))
        }
        guard !choices.isEmpty else { throw UserShaderParseError(line: line, reason: .emptyChoices) }
        return choices
    }
}
