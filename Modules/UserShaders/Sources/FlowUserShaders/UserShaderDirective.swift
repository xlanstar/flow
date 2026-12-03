extension UserShaderParser.Directive {
    /// `//!TYPE [ENUM] [DYNAMIC|CONSTANT] <float|int|uint>` or `//!TYPE [ENUM] DEFINE`.
    struct ParameterType {
        var value: UserShaderParameter.ValueType
        var mode: UserShaderParameter.Mode
        var isEnum: Bool
    }

    func error(_ reason: UserShaderParseError.Reason) -> UserShaderParseError {
        UserShaderParseError(line: line, reason: reason)
    }

    var invalidArgument: UserShaderParseError {
        error(.invalidArgument(directive: name, argument: argument))
    }

    private var words: [Substring] {
        argument.split(whereSeparator: \.isWhitespace)
    }

    /// A name the shader refers to, such as a texture or parameter.
    func identifier() throws(UserShaderParseError) -> String {
        guard argument[...].isIdentifier else { throw error(.invalidName(directive: name, name: argument)) }
        return argument
    }

    func expression() throws(UserShaderParseError) -> UserShaderExpression {
        do {
            return try UserShaderExpression(parsing: argument)
        } catch {
            throw self.error(.invalidExpression(directive: name, error))
        }
    }

    /// `<x> <y>` or `ALIGN`.
    func offset() throws(UserShaderParseError) -> UserShaderPass.Offset {
        if argument == "ALIGN" { return .align }
        let values = words.compactMap { Double($0) }
        guard words.count == 2, values.count == 2, values.allSatisfy(\.isFinite) else { throw invalidArgument }
        return .fixed(x: values[0], y: values[1])
    }

    /// `<bw> <bh> [<tw> <th>]`; the threads default to the block.
    func computeSize() throws(UserShaderParseError) -> UserShaderPass.ComputeSize {
        let values = try positiveIntegers()
        guard values.count == 2 || values.count == 4 else { throw invalidArgument }
        let threads = values.count == 4 ? Array(values[2...]) : values
        return UserShaderPass.ComputeSize(blockWidth: values[0], blockHeight: values[1], threadsWidth: threads[0], threadsHeight: threads[1])
    }

    /// `//!SIZE <w> [<h> [<d>]]`.
    func size() throws(UserShaderParseError) -> [Int] {
        let values = try positiveIntegers()
        // 65536 is above any GPU's limit and keeps the byte count of three dimensions from overflowing.
        guard (1...3).contains(values.count), values.allSatisfy({ $0 <= 65_536 }) else { throw invalidArgument }
        return values
    }

    private func positiveIntegers() throws(UserShaderParseError) -> [Int] {
        let values = words.compactMap { Int($0) }.filter { $0 > 0 }
        guard values.count == words.count else { throw invalidArgument }
        return values
    }

    /// One of a set of upper-case words, such as `//!FILTER LINEAR`.
    func keyword<Keyword: RawRepresentable<String>>() throws(UserShaderParseError) -> Keyword {
        guard let keyword = Keyword(rawValue: argument) else { throw invalidArgument }
        return keyword
    }

    /// `//!VAR <type> <name>` or `//!VAR <type> <name>[<count>]`.
    func variable() throws(UserShaderParseError) -> UserShaderBuffer.Variable {
        let words = words
        guard let typeName = words.first, let type = UserShaderVariableType(glslName: String(typeName)) else { throw invalidArgument }
        let declaration = argument[typeName.endIndex...].filter { !$0.isWhitespace }
        let parts = declaration.split(separator: "[", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts[0][...].isIdentifier else { throw error(.invalidName(directive: name, name: String(parts[0]))) }
        guard parts.count == 2 else { return UserShaderBuffer.Variable(type: type, name: String(parts[0])) }
        guard parts[1].hasSuffix("]"), let count = Int(parts[1].dropLast()), count > 0 else { throw invalidArgument }
        return UserShaderBuffer.Variable(type: type, name: String(parts[0]), arrayCount: count)
    }

    func parameterType() throws(UserShaderParseError) -> ParameterType {
        var words = words[...]
        let isEnum = words.first == "ENUM"
        if isEnum { words = words.dropFirst() }
        let modes: [Substring: UserShaderParameter.Mode] = ["DYNAMIC": .dynamic, "CONSTANT": .constant, "DEFINE": .define]
        let mode = words.first.flatMap { modes[$0] } ?? .variable
        if mode != .variable { words = words.dropFirst() }
        if mode == .define {
            guard words.isEmpty else { throw invalidArgument }
            return ParameterType(value: .int, mode: mode, isEnum: isEnum)
        }
        // An ENUM's value is its choice's index.
        guard words.count == 1, let value = words.first.flatMap({ UserShaderParameter.ValueType(rawValue: String($0)) }),
              !isEnum || value == .int
        else { throw invalidArgument }
        return ParameterType(value: value, mode: mode, isEnum: isEnum)
    }

    /// `//!MINIMUM` or `//!MAXIMUM`.
    func value(of type: UserShaderParameter.ValueType) throws(UserShaderParseError) -> Double {
        guard let value = type.parse(argument[...]) else { throw error(.invalidValue(argument)) }
        return value
    }
}

extension UserShaderParameter.ValueType {
    /// Every finite value of the GLSL type.
    var range: ClosedRange<Double> {
        switch self {
        case .float: -Double(Float.greatestFiniteMagnitude)...Double(Float.greatestFiniteMagnitude)
        case .int: Double(Int32.min)...Double(Int32.max)
        case .uint: 0...Double(UInt32.max)
        }
    }

    func parse(_ text: Substring) -> Double? {
        switch self {
        case .float: Double(text).flatMap { range.contains($0) ? $0 : nil }
        case .int: Int32(text).map(Double.init)
        case .uint: UInt32(text).map(Double.init)
        }
    }
}

extension Substring {
    var trimmed: Substring {
        let start = drop { $0.isWhitespace }
        return start.dropLast(start.reversed().prefix { $0.isWhitespace }.count)
    }

    /// A GLSL identifier: an ASCII letter or `_`, then letters, digits, or `_`.
    var isIdentifier: Bool {
        let letter = { (scalar: Unicode.Scalar) in scalar == "_" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) }
        guard let first = unicodeScalars.first, letter(first) else { return false }
        return unicodeScalars.allSatisfy { letter($0) || ("0"..."9").contains($0) }
    }
}
