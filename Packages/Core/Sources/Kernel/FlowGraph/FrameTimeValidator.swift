public import FlowMedia

/// Checks a Frame Graph segment's output times against its input within one generation, so a segment that would put
/// video out of step with audio is bypassed: PTS strictly increase, and the output covers the input's time (total
/// duration unchanged), within one output frame plus the input the segment holds. Per frame, without allocating.
public struct FrameTimeValidator: Sendable {
    public enum Violation: Error, Sendable, Equatable, CustomStringConvertible {
        /// An output's PTS is not after the previous output's.
        case ptsNotIncreasing(previous: MediaTime, pts: MediaTime)
        /// The output's time moved away from the input's: both measured from the first input's PTS to the latest
        /// frame's end.
        case drift(input: MediaTime, output: MediaTime)

        public var description: String {
            switch self {
            case .ptsNotIncreasing(let previous, let pts):
                "output PTS \(Self.seconds(pts)) does not follow \(Self.seconds(previous))"
            case .drift(let input, let output):
                "output \(Self.seconds(output - input)) \(output < input ? "behind" : "ahead of") input at \(Self.seconds(input))"
            }
        }

        /// Its magnitude to the millisecond, e.g. `0.854 s`: short enough for the statistics OSD.
        static func seconds(_ time: MediaTime) -> String {
            let milliseconds = time.converted(to: 1000).value.magnitude
            let fraction = String(milliseconds % 1000)
            return "\(milliseconds / 1000).\(String(repeating: "0", count: 3 - fraction.count))\(fraction) s"
        }
    }

    /// `SegmentRequirements.heldInputFrames`: how far the input may run ahead of the output.
    public let heldInputFrames: Int
    private var inputStart: MediaTime?
    private var inputEnd = MediaTime.zero
    private var lastInput: MediaTime?
    /// A frame's duration, or the time to the next one where that is longer: a hole in the input is part of its time.
    private var longestInput = MediaTime.zero
    private var lastOutput: (pts: MediaTime, end: MediaTime)?

    public init(heldInputFrames: Int) {
        self.heldInputFrames = heldInputFrames
    }

    /// A frame the segment pulled from its input.
    public mutating func input(pts: MediaTime, duration: MediaTime) {
        if inputStart == nil { inputStart = pts }
        inputEnd = max(inputEnd, pts + duration)
        longestInput = max(longestInput, duration, lastInput.map { pts - $0 } ?? .zero)
        lastInput = pts
    }

    /// A frame the segment returned; the first violation, if any. Ahead of the input by at most the frame's duration
    /// (an output covers its input frame's span); behind by at most that plus the input frames it holds and the one it
    /// reads.
    public mutating func output(pts: MediaTime, duration: MediaTime) -> Violation? {
        if let lastOutput, pts <= lastOutput.pts { return .ptsNotIncreasing(previous: lastOutput.pts, pts: pts) }
        let end = pts + duration
        lastOutput = (pts, end)
        guard let inputStart else { return .drift(input: .zero, output: end - pts) }
        let window = longestInput * Int64(heldInputFrames + 1)
        if pts + duration < inputStart || end > inputEnd + duration || inputEnd > end + duration + window {
            return .drift(input: inputEnd - inputStart, output: end - inputStart)
        }
        return nil
    }

    /// The segment ended the generation (`next()` returned `nil`): the output must end within its last frame's duration
    /// of the input's end.
    public func finish() -> Violation? {
        guard let inputStart else { return nil }
        let (end, tolerance) = lastOutput.map { ($0.end, $0.end - $0.pts) } ?? (inputStart, .zero)
        guard end > inputEnd + tolerance || inputEnd > end + tolerance else { return nil }
        return .drift(input: inputEnd - inputStart, output: end - inputStart)
    }

    /// A new generation.
    public mutating func reset() {
        self = FrameTimeValidator(heldInputFrames: heldInputFrames)
    }
}
