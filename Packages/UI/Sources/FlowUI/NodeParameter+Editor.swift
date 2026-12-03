import FlowPlayerAPI
import Foundation

/// How the Processing page shows and writes a `.number` node parameter.
extension NodeParameter {
    /// Spans a 32-bit type's whole range or more, as a user shader's `//!PARAM` without `//!MINIMUM`／`//!MAXIMUM`:
    /// typed in a field, since a slider cannot pick among its values.
    var isUnbounded: Bool {
        guard case .number(let range, _) = kind else { return false }
        return max(abs(range.lowerBound), abs(range.upperBound)) >= Double(Int32.max)
    }

    /// Decimals a slider shows and takes: about a hundred steps over its range.
    var fractionLength: Int {
        guard case .number(let range, let isInteger) = kind, !isInteger else { return 0 }
        let span = range.upperBound - range.lowerBound
        guard span > 0, span.isFinite else { return 0 }
        return max(0, 2 - Int(log10(span).rounded(.down)))
    }

    /// `value` clamped to the range, whole for an integer, else rounded to `fractionLength` unless typed in a field;
    /// `nil` if not a `.number` or not finite.
    func numberValue(_ value: Double) -> PropertyValue? {
        guard case .number(let range, let isInteger) = kind, value.isFinite else { return nil }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if isInteger { return Int(exactly: clamped.rounded()).map(PropertyValue.int) }
        guard !isUnbounded else { return .double(clamped) }
        let scale = pow(10, Double(fractionLength))
        return .double((clamped * scale).rounded() / scale)
    }
}
