public import FlowModuleAPI

/// `DisplayRuntime.supportedSteps` for `DisplayGraph.compile`, one bit per kind: compiling reads no set
/// (docs/architecture/rendering.md#runtime-interface).
public struct SupportedSteps: Sendable, Equatable {
    /// Every step, as `Metal4DisplayRuntime` runs.
    public static let all = SupportedSteps(mask: .max)

    private let mask: UInt16

    public init(_ kinds: Set<DisplayStep.Kind>) {
        assert(DisplayStep.Kind.allCases.count <= UInt16.bitWidth, "One bit per kind")
        guard kinds.count < DisplayStep.Kind.allCases.count else {
            self = .all
            return
        }
        var mask: UInt16 = 0
        for (bit, kind) in DisplayStep.Kind.allCases.enumerated() where kinds.contains(kind) {
            mask |= 1 << bit
        }
        self.mask = mask
    }

    private init(mask: UInt16) {
        self.mask = mask
    }

    /// Has every kind.
    var isComplete: Bool { mask == .max }

    /// The first step of `entries` not in it.
    func firstMissing(in entries: [StepEntry]) -> DisplayStep.Kind? {
        guard !isComplete else { return nil }
        for case .step(let step) in entries {
            if let missing = step.operation.kinds.first(where: { !contains($0) }) { return missing }
        }
        return nil
    }

    func contains(_ kind: DisplayStep.Kind) -> Bool {
        isComplete || hasBit(of: kind)
    }

    // Apart from `contains`, which then inlines as one comparison for `all`.
    private func hasBit(of kind: DisplayStep.Kind) -> Bool {
        mask & 1 << DisplayStep.Kind.allCases.firstIndex(of: kind).unsafelyUnwrapped != 0
    }
}
