/// An RPN expression of `//!WIDTH`, `//!HEIGHT`, and `//!WHEN`, e.g. `HOOKED.w 2 *` or `OUTPUT.w HOOKED.w 1.3 * >`.
///
/// Tokens are separated by whitespace: a number; `NAME.w`／`NAME.width` and `NAME.h`／`NAME.height` for a texture's
/// size; `+ - * / %` and the comparisons `> < =` (1 or 0) on the top two values; `!` (1 if 0, else 0) on the top one;
/// anything else is a variable (a `//!PARAM` or one of its `ENUM` choices). The stack is checked when parsing.
public struct UserShaderExpression: Sendable, Equatable {
    public enum Term: Sendable, Equatable {
        case constant(Double)
        case reference(Reference)
        case not
        case binary(BinaryOperator)
    }

    /// A value the expression reads; it is evaluated again only when one of these changes.
    public enum Reference: Sendable, Hashable {
        case width(String)
        case height(String)
        case variable(String)
    }

    public enum BinaryOperator: Character, Sendable, Equatable, CaseIterable {
        case add = "+"
        case subtract = "-"
        case multiply = "*"
        case divide = "/"
        case remainder = "%"
        case greater = ">"
        case less = "<"
        case equal = "="
    }

    public var terms: [Term]

    public init(terms: [Term]) {
        self.terms = terms
    }

    public init(parsing text: String) throws(UserShaderExpressionError) {
        terms = try text.split(whereSeparator: \.isWhitespace).map { token throws(UserShaderExpressionError) in
            try Self.term(token)
        }
        guard !terms.isEmpty else { throw .empty }
        var depth = 0
        for term in terms {
            switch term {
            case .constant, .reference: depth += 1
            case .not: guard depth >= 1 else { throw .stackUnderflow }
            case .binary:
                guard depth >= 2 else { throw .stackUnderflow }
                depth -= 1
            }
        }
        guard depth == 1 else { throw .unusedOperands(depth - 1) }
    }

    private static func term(_ token: Substring) throws(UserShaderExpressionError) -> Term {
        for (suffixes, reference) in [([".w", ".width"], Reference.width), ([".h", ".height"], Reference.height)] {
            if let suffix = suffixes.first(where: token.hasSuffix) {
                return .reference(reference(String(token.dropLast(suffix.count))))
            }
        }
        if token == "!" { return .not }
        if token.count == 1, let first = token.first, let binary = BinaryOperator(rawValue: first) { return .binary(binary) }
        if let value = Double(token), value.isFinite { return .constant(value) }
        // libplacebo reads a leading digit as a number: `2x` is a typo, not a variable.
        guard let first = token.first, !first.isNumber, first != "." else { throw .invalidNumber(String(token)) }
        return .reference(.variable(String(token)))
    }

    /// Everything `evaluate` asks `resolve` for.
    public var references: Set<Reference> {
        Set(terms.compactMap { term in
            if case .reference(let reference) = term { reference } else { nil }
        })
    }

    /// The value, with `resolve` giving each reference's value (`nil` when it does not exist).
    public func evaluate(_ resolve: (Reference) -> Double?) throws(UserShaderExpressionError) -> Double {
        var stack: [Double] = []
        stack.reserveCapacity(terms.count)
        for term in terms {
            switch term {
            case .constant(let value): stack.append(value)
            case .reference(let reference):
                guard let value = resolve(reference) else { throw .unresolved(reference) }
                stack.append(value)
            case .not:
                guard let value = stack.popLast() else { throw .stackUnderflow }
                stack.append(value == 0 ? 1 : 0)
            case .binary(let binary):
                guard let right = stack.popLast(), let left = stack.popLast() else { throw .stackUnderflow }
                let result = binary.apply(left, right)
                guard result.isFinite else { throw .notFinite }
                stack.append(result)
            }
        }
        guard let result = stack.first else { throw .empty }
        guard stack.count == 1 else { throw .unusedOperands(stack.count - 1) }
        return result
    }
}

extension UserShaderExpression.BinaryOperator {
    func apply(_ left: Double, _ right: Double) -> Double {
        switch self {
        case .add: left + right
        case .subtract: left - right
        case .multiply: left * right
        case .divide: left / right
        case .remainder: left.truncatingRemainder(dividingBy: right)
        case .greater: left > right ? 1 : 0
        case .less: left < right ? 1 : 0
        // Relative tolerance as libplacebo, so `OUTPUT.w HOOKED.w 2 * =` holds despite rounding.
        case .equal: abs(left - right) <= 1e-6 * max(abs(left), abs(right)) ? 1 : 0
        }
    }
}

public enum UserShaderExpressionError: Error, Sendable, Equatable {
    case empty
    case invalidNumber(String)
    /// An operator without enough operands.
    case stackUnderflow
    /// Values left over besides the result.
    case unusedOperands(Int)
    case unresolved(UserShaderExpression.Reference)
    /// Division by zero or an overflow.
    case notFinite
    /// `//!WIDTH` or `//!HEIGHT` below one pixel.
    case invalidSize(Double)
}

extension UserShaderPass {
    /// What `width`, `height`, and `condition` read: the pass is evaluated again only when one of these changes.
    public var references: Set<UserShaderExpression.Reference> {
        width.references.union(height.references).union(condition.references)
    }

    /// `//!WHEN`.
    public func isEnabled(_ resolve: (UserShaderExpression.Reference) -> Double?) throws(UserShaderExpressionError) -> Bool {
        try condition.evaluate(resolve) != 0
    }

    /// `//!WIDTH` × `//!HEIGHT`, rounded to whole pixels.
    public func outputSize(
        _ resolve: (UserShaderExpression.Reference) -> Double?
    ) throws(UserShaderExpressionError) -> (width: Int, height: Int) {
        let width = try width.evaluate(resolve).rounded()
        let height = try height.evaluate(resolve).rounded()
        for value in [width, height] where !(1...Double(Int32.max)).contains(value) {
            throw .invalidSize(value)
        }
        return (Int(width), Int(height))
    }
}

extension UserShader {
    /// An expression variable: a parameter's value from `parameterValues` (normalized; its default when absent), or the
    /// index of an `ENUM` choice; `nil` for other names.
    public func variable(_ name: String, parameterValues: [String: Double] = [:]) -> Double? {
        for parameter in parameters {
            if parameter.name == name { return parameter.normalized(parameterValues[name]) }
            if let index = parameter.choices.firstIndex(of: name) { return Double(index) }
        }
        return nil
    }
}

extension UserShaderParameter {
    /// Clamped to the range and rounded for integer types; the default for `nil` or NaN.
    func normalized(_ value: Double?) -> Double {
        guard let value, !value.isNaN else { return defaultValue }
        let clamped = min(max(value, minimum), maximum)
        return type == .float ? clamped : clamped.rounded()
    }
}
