import FlowMedia
import FlowModuleAPI

/// The output times of one group of a Metal 4 Frame Graph segment, and the input frames each output reads
/// (docs/architecture/modules.md#metal). It asks for input frames and gives outputs one by one; what frames hold is up
/// to its caller, so it needs no GPU.
struct FrameTimeline<Frame> {
    /// What to do next.
    enum Step {
        /// Get the next input frame: `append` it, or `endInput`.
        case pull
        case output(Output)
        /// The generation is over.
        case end
    }

    struct Output: Equatable {
        var pts: MediaTime
        var duration: MediaTime
        /// From the current frame (0) to the next, below 1; 0 at an input frame's time and without a next frame.
        var position: Double
        /// The current frame is the output, for a node that passes input frames.
        var isInputFrame: Bool
        /// Not shown (`FrameSource.reset(landing:)`): any picture will do.
        var isSkippable: Bool
        /// Of the output, as `Metal4WindowFrame.index`: another one for each, skipping a number where the input does.
        var index: UInt64
    }

    struct Entry {
        var frame: Frame
        var pts: MediaTime
        var duration: MediaTime
        /// When its picture belongs: `pts`, or the film's time of a telecined frame.
        var time: MediaTime
        /// `Metal4WindowFrame.index`.
        var index: UInt64
    }

    /// An output this close to an input frame is at it: Matroska rounds PTS to milliseconds.
    static var tolerance: MediaTime { MediaTime(value: 1, timescale: 1000) }

    let window: FrameWindow
    let passesInputFrames: Bool
    /// `nil`: one output per input frame, at its time.
    private let outputDuration: MediaTime?
    /// Half a field of soft telecined film to be retimed, whose frames last three and two fields in turn; else `nil`.
    private let halfField: MediaTime?
    /// Between two frames, above which windows do not reach across.
    private let longestInterval: MediaTime
    /// Input frames from the first one an output may still read.
    private var held: [Entry] = []
    /// In `held`; at its end while the next output's current frame has not come.
    private var current = 0
    private var first: (pts: MediaTime, repeatsField: Bool)?
    private var lastPTS: MediaTime?
    private var hasEnded = false
    /// Outputs of this generation.
    private var outputCount: Int64 = 0
    /// Same rate: the last output's current frame is still `current`.
    private var isOutputOpen = false
    /// Nanoseconds.
    private var landing: Int64?
    private var nextIndex: UInt64 = 1
    private var lastOutput: (index: UInt64, input: UInt64) = (0, 0)

    /// `output`: the rate of its outputs, the input's or, with a known one and `window.after` above 0, a higher one.
    init(window: FrameWindow, passesInputFrames: Bool, input: StreamSpec, output: FrameRate?) {
        self.window = window
        self.passesInputFrames = passesInputFrames
        let isRetimed = output != input.frameRate
        outputDuration = isRetimed ? output?.frameDuration : nil
        halfField = isRetimed ? input.timeGrid.map { MediaTime(nanoseconds: $0.frameDuration.nanoseconds / 2) } : nil
        let eighth = MediaTime(value: 1, timescale: 8)
        longestInterval = input.frameRate.map { max(eighth, $0.frameDuration * 3) } ?? eighth
    }

    /// Input frames held.
    var heldCount: Int { held.count }

    /// The next input frame, in PTS order. `repeatedFields`: its `FrameFields.repeatedFields`.
    mutating func append(_ frame: Frame, pts: MediaTime, duration: MediaTime, repeatedFields: UInt8) {
        if let lastPTS, pts - lastPTS > longestInterval { nextIndex += 1 }
        lastPTS = pts
        let repeatsField = repeatedFields > 0
        let start = first ?? (pts, repeatsField)
        first = start
        var time = pts
        // Later by half the field it repeats, unless the first frame repeats one too: evenly spaced, whichever of the two
        // comes first. Not from durations: a still's is any length, and MP4 gives those of the decode order.
        if let halfField, repeatsField != start.repeatsField {
            time = repeatsField ? time + halfField : time - halfField
        }
        held.append(Entry(frame: frame, pts: pts, duration: duration, time: time, index: nextIndex))
        nextIndex += 1
    }

    /// No input frame follows in this generation.
    mutating func endInput() {
        hasEnded = true
    }

    /// A new generation, with the landing of `FrameSource.reset(landing:)`; lets go of every frame.
    mutating func reset(landing: Int64?) {
        self.landing = landing
        held = []
        current = 0
        first = nil
        lastPTS = nil
        hasEnded = false
        outputCount = 0
        isOutputOpen = false
        nextIndex += 1
    }

    /// The input frame `offset` from the current one of the last `.output`, until `finishOutput()`: past the
    /// generation's start or end, or a gap, the nearest one on this side.
    func frame(_ offset: Int) -> Entry {
        let step = offset < 0 ? -1 : 1
        var found = current
        for _ in 0..<abs(offset) {
            let next = found + step
            guard held.indices.contains(next), held[max(found, next)].index == held[min(found, next)].index + 1 else { break }
            found = next
        }
        return held[found]
    }

    /// The last `.output` is made: lets go of the frames only it could read. `next()` does it too.
    mutating func finishOutput() {
        guard isOutputOpen else { return }
        isOutputOpen = false
        advance()
    }

    mutating func next() -> Step {
        finishOutput()
        guard first != nil else { return hasEnded ? .end : .pull }
        let (pts, duration): (MediaTime, MediaTime)
        if let outputDuration {
            (pts, duration) = (outputTime(outputCount), outputDuration)
            while current + 1 < held.count, held[current + 1].time <= pts + Self.tolerance {
                advance()
            }
            if outputCount > 0, current + 1 == held.count {
                guard hasEnded else { return .pull }
                if pts + Self.tolerance >= held[current].pts + held[current].duration { return .end }
            }
        } else {
            guard current < held.count else { return hasEnded ? .end : .pull }
            (pts, duration) = (held[current].pts, held[current].duration)
        }

        let entry = held[current]
        let isAtInput = outputDuration == nil || pts - entry.time <= Self.tolerance
        let hasNext = frame(1).index != entry.index
        let hasNoNext = !hasNext && (current + 1 < held.count || hasEnded)
        let isInputFrame = passesInputFrames && (isAtInput || hasNoNext)
        let isSkippable = isBeforeLanding()
        if !isInputFrame, !isSkippable, held.count <= current + window.after, !hasEnded { return .pull }
        var position = 0.0
        if !isAtInput, hasNext {
            position = min((pts - entry.time).seconds / (held[current + 1].time - entry.time).seconds, 1 - 0x1p-20)
        }
        outputCount += 1
        isOutputOpen = outputDuration == nil
        lastOutput = (lastOutput.index + (entry.index > lastOutput.input + 1 ? 2 : 1), entry.index)
        return .output(Output(
            pts: pts, duration: duration, position: position, isInputFrame: isInputFrame, isSkippable: isSkippable, index: lastOutput.index
        ))
    }

    /// Whether another output, which starts before the landing, is known to follow the next one.
    private func isBeforeLanding() -> Bool {
        guard let landing, let last = held.last else { return false }
        if outputDuration == nil { return current + 1 < held.count && held[current + 1].pts.nanoseconds < landing }
        let following = outputTime(outputCount + 1)
        return following.nanoseconds < landing && following + Self.tolerance < last.pts + last.duration
    }

    /// Of output `count` at a new rate; from the first frame, so no rounding accumulates.
    private func outputTime(_ count: Int64) -> MediaTime {
        guard let first, let outputDuration else { return .zero }
        return first.pts + outputDuration * count
    }

    /// To the next current frame; lets go of the one that leaves the window.
    private mutating func advance() {
        current += 1
        if current > window.before {
            held.removeFirst()
            current -= 1
        }
    }
}
