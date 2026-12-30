import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Synchronization
import Testing

/// `FrameTimeValidator`: PTS strictly increase and the output keeps the input's time.
struct FrameTimeValidatorTests {
    /// What the segment did, in order: pulled an input frame or returned an output frame, `count` frames at `rate`.
    enum Step {
        case input(Int, rate: Int32)
        case output(Int, rate: Int32)
    }

    /// Frame `index` at `rate` from PTS 0.
    static func frame(_ index: Int, rate: Int32) -> (pts: MediaTime, duration: MediaTime) {
        let duration = FrameRate(rate).frameDuration
        return (duration * Int64(index), duration)
    }

    /// The first violation of `steps`, then of the end.
    static func firstViolation(_ steps: [Step], heldInputFrames: Int = 0) -> FrameTimeValidator.Violation? {
        var validator = FrameTimeValidator(heldInputFrames: heldInputFrames)
        for step in steps {
            switch step {
            case .input(let index, let rate):
                let frame = frame(index, rate: rate)
                validator.input(pts: frame.pts, duration: frame.duration)
            case .output(let index, let rate):
                let frame = frame(index, rate: rate)
                if let violation = validator.output(pts: frame.pts, duration: frame.duration) { return violation }
            }
        }
        return validator.finish()
    }

    /// Each input frame read, then output, `count` frames.
    static func passthrough(_ count: Int, rate: Int32 = 30) -> [Step] {
        (0..<count).flatMap { [Step.input($0, rate: rate), .output($0, rate: rate)] }
    }

    @Test func passthroughIsValid() {
        #expect(Self.firstViolation(Self.passthrough(10)) == nil)
        #expect(Self.firstViolation([]) == nil)
    }

    @Test func ptsMustIncrease() {
        let repeated: [Step] = [.input(0, rate: 30), .output(0, rate: 30), .input(1, rate: 30), .output(0, rate: 30)]
        #expect(Self.firstViolation(repeated) == .ptsNotIncreasing(previous: .zero, pts: .zero))
        let backwards: [Step] = Self.passthrough(3) + [.output(1, rate: 30)]
        let second = Self.frame(1, rate: 30).pts
        #expect(Self.firstViolation(backwards) == .ptsNotIncreasing(previous: Self.frame(2, rate: 30).pts, pts: second))
    }

    @Test func anOutputBeforeAnyInputDrifts() {
        #expect(Self.firstViolation([.output(0, rate: 30)]) != nil)
    }

    /// Outputs at twice the input's pace run ahead of it.
    @Test func outputAheadOfTheInputDrifts() {
        let steps: [Step] = (0..<4).flatMap { [Step.input($0, rate: 30), .output(2 * $0, rate: 30), .output(2 * $0 + 1, rate: 30)] }
        let violation = Self.firstViolation(steps)
        #expect(violation == .drift(input: Self.frame(2, rate: 30).pts, output: Self.frame(4, rate: 30).pts))
    }

    /// Outputs at half the input's pace fall behind it by more than the frames the segment holds.
    @Test(arguments: [0, 2])
    func outputBehindTheInputDrifts(heldInputFrames: Int) {
        let steps: [Step] = (0..<20).flatMap { [Step.input(2 * $0, rate: 30), .input(2 * $0 + 1, rate: 30), .output($0, rate: 30)] }
        let held = Self.firstViolation(steps, heldInputFrames: heldInputFrames)
        // Behind by n frames after the nth output: drifts once n exceeds one frame plus the window.
        let output = heldInputFrames + 3
        #expect(held == .drift(input: Self.frame(2 * output, rate: 30).pts, output: Self.frame(output, rate: 30).pts))
    }

    /// A segment that reads its time window ahead stays within it.
    @Test func readAheadWithinTheHeldFramesIsValid() {
        let steps: [Step] = (0..<4).map { Step.input($0, rate: 30) }
            + (0..<10).flatMap { [Step.output($0, rate: 30), .input($0 + 4, rate: 30)] }
            + (10..<14).map { Step.output($0, rate: 30) }
        #expect(Self.firstViolation(steps, heldInputFrames: 2) == nil)
        #expect(Self.firstViolation(steps, heldInputFrames: 0) != nil)
    }

    /// Retimes 24 fps input that has a hole of a quarter second to `rate`, as an interpolator with a window of one frame
    /// ahead: the output goes on evenly through the hole, and falls behind the input by it while the frame after it is
    /// held. `slowdown` stretches the output's times.
    static func violationAcrossAHole(rate: FrameRate, slowdown: Int64 = 1) -> FrameTimeValidator.Violation? {
        var validator = FrameTimeValidator(heldInputFrames: 2)
        let duration = FrameRate(24).frameDuration
        let input = (0..<48).map { duration * Int64($0) + ($0 < 24 ? .zero : MediaTime(value: 1, timescale: 4)) }
        var read = 0
        var output = MediaTime.zero
        while let last = input.last, output < last + duration {
            while read < input.count, read == 0 || input[read - 1] <= output {
                validator.input(pts: input[read], duration: duration)
                read += 1
            }
            if let violation = validator.output(pts: output * slowdown, duration: rate.frameDuration * slowdown) { return violation }
            output += rate.frameDuration
        }
        return validator.finish()
    }

    /// A frame lasts until the next one, whatever its duration says, so a hole in the input is part of its time.
    @Test func aHoleInTheInputIsValid() {
        #expect(Self.violationAcrossAHole(rate: FrameRate(60)) == nil)
        #expect(Self.violationAcrossAHole(rate: FrameRate(24)) == nil)
        #expect(Self.violationAcrossAHole(rate: FrameRate(60), slowdown: 2) != nil, "Outputs at half the pace still drift")
    }

    /// Ending short of the input by more than an output frame changes the total duration.
    @Test func endingEarlyDrifts() {
        let steps = Self.passthrough(10) + [.input(10, rate: 30), .input(11, rate: 30)]
        #expect(Self.firstViolation(steps, heldInputFrames: 2) == .drift(input: Self.frame(12, rate: 30).pts, output: Self.frame(10, rate: 30).pts))
        #expect(Self.firstViolation([.input(0, rate: 30)]) == .drift(input: Self.frame(1, rate: 30).pts, output: .zero))
    }

    /// Read in the statistics OSD, so to the millisecond.
    @Test func descriptionRoundsToMilliseconds() {
        let behind = FrameTimeValidator.Violation.drift(input: MediaTime(seconds: 3.878), output: MediaTime(seconds: 3.0238541666666667))
        #expect(behind.description == "output 0.854 s behind input at 3.878 s")
        let ahead = FrameTimeValidator.Violation.drift(input: MediaTime(value: 1, timescale: 30), output: MediaTime(value: 2, timescale: 30))
        #expect(ahead.description == "output 0.033 s ahead of input at 0.033 s")
        let repeated = FrameTimeValidator.Violation.ptsNotIncreasing(previous: MediaTime(seconds: 12.5), pts: MediaTime(seconds: 12.005))
        #expect(repeated.description == "output PTS 12.005 s does not follow 12.500 s")
    }

    @Test func resetStartsAGeneration() {
        var validator = FrameTimeValidator(heldInputFrames: 0)
        let late = Self.frame(100, rate: 30)
        validator.input(pts: late.pts, duration: late.duration)
        #expect(validator.output(pts: late.pts, duration: late.duration) == nil)
        validator.reset()
        let first = Self.frame(0, rate: 30)
        validator.input(pts: first.pts, duration: first.duration)
        #expect(validator.output(pts: first.pts, duration: first.duration) == nil)
        #expect(validator.finish() == nil)
    }

    /// Retiming to another rate keeps the input's time, as `MockFrameSegment` resamples.
    @Test(arguments: [(Int32(24), Int32(60)), (60, 24), (30, 24), (24, 30)])
    func retimingIsValid(input: Int32, output: Int32) async throws {
        let spec = StreamSpec(
            size: MockRootSource.defaultSpec.size, pixelFormat: .nv12, color: .bt709, geometry: .identity, frameRate: FrameRate(input)
        )
        let observed = try ObservedSource(MockRootSource(spec: spec, count: Int(input) * 2))
        let segment = try MockFrameSegment(
            input: observed, maxHeldFrames: 1, configuration: .init(retiming: .frameRate(FrameRate(output)))
        )
        var outputs = 0
        while let frame = try await segment.next() {
            outputs += 1
            #expect(observed.validator.withLock { $0.output(pts: frame.pts, duration: frame.duration) } == nil)
        }
        #expect(observed.validator.withLock { $0.finish() } == nil)
        #expect(outputs >= Int(output) * 2 - 1)
    }
}

/// Feeds the frames a segment pulls to a validator.
private final class ObservedSource: FrameSource {
    let input: any FrameSource
    let validator = Mutex(FrameTimeValidator(heldInputFrames: 0))

    init(_ input: any FrameSource) {
        self.input = input
    }

    var spec: StreamSpec { input.spec }

    func next() async throws -> VideoFrame? {
        guard let frame = try await input.next() else { return nil }
        validator.withLock { $0.input(pts: frame.pts, duration: frame.duration) }
        return frame
    }

    func reset() {
        input.reset()
    }
}
