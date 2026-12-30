@testable import FlowMetal
import FlowMedia
import FlowModuleAPI
import Testing

/// `FrameTimeline` fed frame by frame as `Metal4FrameSegment` feeds it, a frame being its number in the input.
@Suite("FrameTimeline")
struct FrameTimelineTests {
    static let film = FrameRate(24_000, 1001)
    static let ntsc60 = FrameRate(60_000, 1001)
    static let next = FrameWindow(after: 1)

    typealias Input = (pts: MediaTime, duration: MediaTime)

    struct Output {
        var value: FrameTimeline<Int>.Output
        /// Frame number and index at each offset of the window.
        var frames: [(number: Int, index: UInt64)]

        /// `frames` around the current one, at `before` in it.
        var numbers: [Int] { frames.map(\.number) }
        var pts: MediaTime { value.pts }
        var position: Double { value.position }
    }

    static func timeline(
        window: FrameWindow = next, passes: Bool = true, from input: FrameRate?, to output: FrameRate?, timeGrid: FrameRate? = nil
    ) -> FrameTimeline<Int> {
        let spec = StreamSpec(
            size: PixelSize(width: 64, height: 32), pixelFormat: .nv12, color: .bt709, geometry: .identity, frameRate: input, timeGrid: timeGrid
        )
        return FrameTimeline(window: window, passesInputFrames: passes, input: spec, output: output)
    }

    struct Run {
        var outputs: [Output] = []
        /// Most frames held at once.
        var held = 0
        /// Input frames read.
        var pulled = 0
    }

    /// Feeds it `frames`, which repeat `repeatedFields` (none if empty), until the end, or `limit` outputs.
    static func run(_ timeline: inout FrameTimeline<Int>, _ frames: [Input], repeatedFields: [UInt8] = [], limit: Int = .max) -> Run {
        var run = Run()
        while run.outputs.count < limit {
            switch timeline.next() {
            case .pull:
                if run.pulled < frames.count {
                    let frame = frames[run.pulled]
                    let repeats = repeatedFields.isEmpty ? 0 : repeatedFields[run.pulled]
                    timeline.append(run.pulled, pts: frame.pts, duration: frame.duration, repeatedFields: repeats)
                    run.pulled += 1
                } else {
                    timeline.endInput()
                }
                run.held = max(run.held, timeline.heldCount)
            case .output(let output):
                let window = (-timeline.window.before...timeline.window.after).map { timeline.frame($0) }
                run.outputs.append(Output(value: output, frames: window.map { ($0.frame, $0.index) }))
                timeline.finishOutput()
            case .end:
                return run
            }
        }
        return run
    }

    /// `count` frames at `rate` from `start`.
    static func frames(_ count: Int, at rate: FrameRate, from start: MediaTime = .zero) -> [Input] {
        (0..<count).map { (start + rate.frameDuration * Int64($0), rate.frameDuration) }
    }

    /// `frames` with PTS and durations rounded to milliseconds, as Matroska stores them.
    static func milliseconds(_ frames: [Input]) -> [Input] {
        frames.map { ($0.pts.converted(to: 1000), $0.duration.converted(to: 1000)) }
    }

    static func rounded(_ positions: [Double]) -> [Double] {
        positions.map { ($0 * 1000).rounded() / 1000 }
    }

    // MARK: New rate

    @Test("Film to 59.94 fps: five phases, each fifth output an input frame, at even times", arguments: [
        FrameWindow(after: 1), FrameWindow(before: 1, after: 2),
    ])
    func filmTo60(window: FrameWindow) {
        var timeline = Self.timeline(window: window, from: Self.film, to: Self.ntsc60)
        let run = Self.run(&timeline, Self.frames(48, at: Self.film))
        let outputs = run.outputs
        #expect(outputs.count == 120)
        #expect(Self.rounded(outputs.prefix(10).map(\.position)) == [0, 0.4, 0.8, 0.2, 0.6, 0, 0.4, 0.8, 0.2, 0.6])
        #expect(outputs.prefix(10).map { $0.numbers[window.before] } == [0, 0, 0, 1, 1, 2, 2, 2, 3, 3])
        for (index, output) in outputs.enumerated() {
            #expect(output.pts == Self.ntsc60.frameDuration * Int64(index) && output.value.duration == Self.ntsc60.frameDuration)
            // At the input frames, and past the last one.
            #expect(output.value.isInputFrame == (index % 5 == 0 || index >= 118), "Output \(index)")
        }
        #expect(run.held == window.before + 1 + window.after)
    }

    @Test("Offsets are the neighbors of the current frame, with consecutive indices")
    func neighbors() {
        var timeline = Self.timeline(window: FrameWindow(before: 1, after: 2), from: Self.film, to: Self.ntsc60)
        let outputs = Self.run(&timeline, Self.frames(6, at: Self.film)).outputs
        #expect(outputs[1].numbers == [0, 0, 1, 2], "No frame before the first")
        #expect(outputs[3].numbers == [0, 1, 2, 3])
        #expect(outputs[3].frames.map(\.index) == [1, 2, 3, 4])
        #expect(outputs[11].numbers == [3, 4, 5, 5], "No second frame after the one before the last")
    }

    @Test("Millisecond PTS: outputs within 1 ms of an input frame are that frame, at a time of their own")
    func matroska() {
        var timeline = Self.timeline(window: FrameWindow(before: 1, after: 2), from: Self.film, to: Self.ntsc60)
        let outputs = Self.run(&timeline, Self.milliseconds(Self.frames(2400, at: Self.film))).outputs
        #expect(outputs.count == 6000)
        #expect(outputs.count { $0.value.isInputFrame } == 1202)
        #expect(outputs.allSatisfy { $0.position <= 0.85 }, "None just before the next frame")
        for (index, output) in outputs.enumerated() {
            #expect(output.pts == Self.ntsc60.frameDuration * Int64(index))
        }
    }

    @Test("From 24000/1001 to 60 fps, 1 of 20 outputs meets an input frame exactly")
    func exact60() {
        var timeline = Self.timeline(from: Self.film, to: FrameRate(60))
        let outputs = Self.run(&timeline, Self.frames(2400, at: Self.film)).outputs
        #expect(outputs.count == 6006)
        #expect((290...310).contains(outputs.count { $0.value.isInputFrame }))
    }

    /// Frames lasting `fields` of the 59.94 Hz field grid each, one after the other.
    static func frames(fields: [Int64]) -> [Input] {
        var start: Int64 = 0
        return fields.map { count in
            defer { start += count }
            return (ntsc60.frameDuration * start, ntsc60.frameDuration * count)
        }
    }

    /// How far each interpolated output's picture is ahead of its time (behind: negative), in fields, with the picture
    /// of a position as far between the PTS of its two frames; `nil` for outputs that are an input frame.
    static func lead(_ outputs: [Output], over input: [Input]) -> [Double?] {
        outputs.map { output in
            guard output.position > 0 else { return nil }
            let (from, to) = (input[output.numbers[0]].pts.seconds, input[output.numbers[1]].pts.seconds)
            return (from + output.position * (to - from) - output.pts.seconds) / ntsc60.frameDuration.seconds
        }
    }

    @Test("Soft telecine: positions follow the film's even time, whichever of 3 and 2 fields comes first", arguments: [[3, 2], [2, 3]])
    func telecine(fields: [Int64]) {
        let fields = (0..<48).map { fields[$0 % 2] }
        var timeline = Self.timeline(from: Self.film, to: Self.ntsc60, timeGrid: Self.ntsc60)
        let outputs = Self.run(&timeline, Self.frames(fields: fields), repeatedFields: fields.map { UInt8($0 - 2) }).outputs
        #expect(outputs.count == 120)
        #expect(Self.rounded(outputs.prefix(5).map(\.position)) == [0, 0.4, 0.8, 0.2, 0.6])
        #expect(Set(Self.rounded(outputs.prefix(115).map(\.position))) == [0, 0.4, 0.8, 0.2, 0.6])
        #expect(outputs[5].pts == Self.ntsc60.frameDuration * 5)
    }

    /// MP4 stores the time to the next frame in decode order, which with B-frames is another frame's duration.
    @Test("Soft telecine with B-frames in MP4: the film's even time, though durations are those of the decode order")
    func telecineWithDecodeOrderDurations() {
        let fields = (0..<48).map { Int64($0.isMultiple(of: 2) ? 3 : 2) }
        var input = Self.frames(fields: fields)
        // I0 P3 B1 B2 P6 B4 B5 ...
        let decodeOrder = [0] + stride(from: 3, to: 48, by: 3).flatMap { [$0, $0 - 2, $0 - 1] } + [46, 47]
        for (place, frame) in decodeOrder.enumerated() { input[frame].duration = Self.ntsc60.frameDuration * fields[place] }
        var timeline = Self.timeline(from: Self.film, to: Self.ntsc60, timeGrid: Self.ntsc60)
        let outputs = Self.run(&timeline, input, repeatedFields: fields.map { UInt8($0 - 2) }).outputs
        #expect(Self.rounded(outputs.prefix(115).map(\.position)) == (0..<115).map { [0, 0.4, 0.8, 0.2, 0.6][$0 % 5] })
    }

    @Test("Soft telecine around a long frame: no picture is more than half a field from its time", arguments: [0, 1, 7], [UInt8(0), 1, 4])
    func telecineAroundALongFrame(long: Int, repeatedFields: UInt8) {
        var fields = (0..<24).map { Int64($0.isMultiple(of: 2) ? 3 : 2) }
        var repeats = fields.map { UInt8($0 - 2) }
        fields[long] = 60
        repeats[long] = repeatedFields
        let input = Self.frames(fields: fields)
        var timeline = Self.timeline(from: Self.film, to: Self.ntsc60, timeGrid: Self.ntsc60)
        let outputs = Self.run(&timeline, input, repeatedFields: repeats).outputs
        #expect(outputs.count == Int(fields.reduce(0, +)))
        let leads = Self.lead(outputs, over: input).compactMap(\.self)
        #expect(leads.count > 20)
        #expect(leads.allSatisfy { abs($0) < 0.51 }, "\(leads)")
        // Held until the next frame, which half a field may put an output earlier or later.
        let holding = outputs.count { $0.numbers[0] == long && $0.position == 0 }
        #expect((59...61).contains(holding), "The long frame is held, not mixed")
    }

    @Test("Without repeated fields a field grid leaves the frames at their PTS: durations alone correct nothing")
    func telecineWithoutRepeatedFields() {
        let input = Self.frames(fields: (0..<24).map { $0.isMultiple(of: 2) ? 3 : 2 })
        var timeline = Self.timeline(from: Self.film, to: Self.ntsc60, timeGrid: Self.ntsc60)
        let outputs = Self.run(&timeline, input).outputs
        #expect(Self.rounded(outputs.prefix(5).map(\.position)) == [0, 0.333, 0.667, 0, 0.5])
        #expect(Self.lead(outputs, over: input).allSatisfy { abs($0 ?? 0) < 0.001 })
    }

    @Test("Across a hole the earlier frame holds, and windows do not reach over it")
    func hole() {
        let rate = FrameRate(24)
        let input = Self.frames(4, at: rate) + Self.frames(4, at: rate, from: MediaTime(value: 1, timescale: 2))
        var timeline = Self.timeline(window: FrameWindow(before: 1, after: 2), from: rate, to: FrameRate(48))
        let outputs = Self.run(&timeline, input).outputs
        #expect(outputs.count == 32, "Even through the hole")
        let inside = outputs.filter { (3..<4).contains($0.numbers[1]) }
        #expect(inside.count == 18)
        #expect(inside.allSatisfy { $0.value.isInputFrame && $0.position == 0 })
        #expect(outputs[5].numbers == [1, 2, 3, 3])
        let after = outputs[25]
        #expect(after.numbers == [4, 4, 5, 6])
        #expect(outputs[5].frames[1].index + 3 == after.frames[1].index, "Frame 3's, and one skipped for the hole")
    }

    @Test("An interval of up to 125 ms or three frames is no hole")
    func longInterval() {
        let slow = FrameRate(5)
        var timeline = Self.timeline(from: slow, to: FrameRate(10))
        let outputs = Self.run(&timeline, [(.zero, slow.frameDuration), (MediaTime(value: 3, timescale: 5), slow.frameDuration)]).outputs
        #expect(Self.rounded(outputs.map(\.position)) == [0, 0.167, 0.333, 0.5, 0.667, 0.833, 0, 0])
    }

    @Test("Variable frame durations: positions follow the real intervals")
    func variableRate() {
        let input: [Input] = [(0, 20), (20, 60), (80, 40)].map { (MediaTime(value: $0.0, timescale: 1000), MediaTime(value: $0.1, timescale: 1000)) }
        var timeline = Self.timeline(from: FrameRate(25), to: FrameRate(100))
        let outputs = Self.run(&timeline, input).outputs
        #expect(outputs.count == 12)
        #expect(Self.rounded(outputs.map(\.position)) == [0, 0.5, 0, 0.167, 0.333, 0.5, 0.667, 0.833, 0, 0, 0, 0])
    }

    @Test("A node that does not pass input frames gets every output, at position 0 with the edge repeated where none follows")
    func withoutPassing() {
        var timeline = Self.timeline(passes: false, from: FrameRate(30), to: FrameRate(60))
        let outputs = Self.run(&timeline, Self.frames(2, at: FrameRate(30))).outputs
        #expect(outputs.map(\.value.isInputFrame) == [false, false, false, false])
        #expect(outputs.map(\.position) == [0, 0.5, 0, 0])
        #expect(outputs.map(\.numbers) == [[0, 1], [0, 1], [1, 1], [1, 1]])
        #expect(outputs.map(\.value.index) == [1, 2, 3, 4])
    }

    @Test("One frame lasts its duration", arguments: [FrameRate(24), FrameRate(60)])
    func oneFrame(rate: FrameRate) {
        var timeline = Self.timeline(from: FrameRate(24), to: rate)
        let outputs = Self.run(&timeline, Self.frames(1, at: FrameRate(24))).outputs
        #expect(outputs.count == (rate == FrameRate(24) ? 1 : 3))
        #expect(outputs.allSatisfy { $0.value.isInputFrame })
        #expect(Self.run(&timeline, []).outputs.isEmpty, "The end stays")
    }

    @Test("A frame shorter than an output still gets one; an empty generation none")
    func shortest() {
        var timeline = Self.timeline(from: FrameRate(24), to: FrameRate(60))
        #expect(Self.run(&timeline, [(.zero, .zero)]).outputs.count == 1)
        timeline.reset(landing: nil)
        #expect(Self.run(&timeline, []).outputs.isEmpty)
    }

    // MARK: Same rate

    @Test("Same rate: every input frame's own time, ±2 frames around it, repeated at the edges", arguments: [nil, film])
    func sameRate(rate: FrameRate?) {
        let input = Self.milliseconds(Self.frames(6, at: Self.film))
        var timeline = Self.timeline(window: FrameWindow(before: 2, after: 2), passes: false, from: rate, to: rate)
        let run = Self.run(&timeline, input)
        let outputs = run.outputs
        #expect(outputs.map(\.pts) == input.map(\.pts))
        #expect(outputs.map(\.value.duration) == input.map(\.duration))
        #expect(outputs.allSatisfy { $0.position == 0 && !$0.value.isInputFrame })
        #expect(outputs.map(\.numbers) == [
            [0, 0, 0, 1, 2], [0, 0, 1, 2, 3], [0, 1, 2, 3, 4], [1, 2, 3, 4, 5], [2, 3, 4, 5, 5], [3, 4, 5, 5, 5],
        ])
        #expect(run.held == 5)
    }

    @Test("Without a window a frame is held only until its output is made")
    func singleFrame() {
        var timeline = Self.timeline(window: .single, passes: false, from: Self.film, to: Self.film)
        let run = Self.run(&timeline, Self.frames(3, at: Self.film), limit: 2)
        #expect(run.outputs.map(\.numbers) == [[0], [1]])
        #expect(run.held == 1 && run.pulled == 2 && timeline.heldCount == 0)
    }

    // MARK: Generations

    @Test("After a reset the first output needs one input frame, and indices go on with a gap")
    func reset() {
        var timeline = Self.timeline(window: FrameWindow(before: 1, after: 2), from: Self.film, to: Self.ntsc60)
        let before = Self.run(&timeline, Self.frames(10, at: Self.film), limit: 12).outputs
        timeline.reset(landing: nil)
        #expect(timeline.heldCount == 0)
        let start = MediaTime(value: 100, timescale: 1)
        let run = Self.run(&timeline, Self.frames(10, at: Self.film, from: start), limit: 1)
        let outputs = run.outputs
        #expect(outputs.map(\.pts) == [start] && run.pulled == 1)
        let last = before.flatMap { $0.frames.map(\.index) }.max() ?? 0
        #expect(outputs[0].frames[1].index == last + 2)
        #expect(outputs[0].value.index > (before.last?.value.index ?? 0) + 1)
    }

    @Test("Before the landing only outputs another one before it follows are skippable", arguments: [true, false])
    func landing(retimes: Bool) {
        let rate = FrameRate(25)
        let input = Self.frames(10, at: rate)
        let target: Int64 = 200_000_000
        for landing in [target - 1, target, target + 1] {
            var timeline = Self.timeline(passes: false, from: rate, to: retimes ? FrameRate(50) : rate)
            timeline.reset(landing: landing)
            let outputs = Self.run(&timeline, input).outputs
            // A seek shows the first output at or after its target, or the one before that, which lasts until then.
            let shown = outputs.lastIndex { $0.pts.nanoseconds < landing } ?? 0
            #expect(outputs.map(\.value.isSkippable) == outputs.indices.map { $0 < shown }, "Landing \(landing)")
        }
    }

    @Test("A frame before a hole the landing is in is shown, though its duration ends before", arguments: [true, false])
    func landingInAHole(retimes: Bool) {
        let rate = FrameRate(25)
        let input = Self.frames(2, at: rate) + Self.frames(2, at: rate, from: MediaTime(value: 1, timescale: 1))
        var timeline = Self.timeline(passes: false, from: rate, to: retimes ? FrameRate(50) : rate)
        timeline.reset(landing: 500_000_000)
        let outputs = Self.run(&timeline, input).outputs
        let shown = outputs.last { $0.pts.nanoseconds < 500_000_000 }
        #expect(shown?.value.isSkippable == false && shown?.numbers[0] == 1)
        #expect(outputs.first?.value.isSkippable == true)
    }

    @Test("Past the end the last output is shown", arguments: [FrameRate(25), FrameRate(60)])
    func landingPastTheEnd(rate: FrameRate) {
        // The last frame ends before the next output would start.
        let input = Self.frames(4, at: FrameRate(25)) + [(MediaTime(value: 4, timescale: 25), MediaTime(value: 5, timescale: 1000))]
        var timeline = Self.timeline(passes: false, from: FrameRate(25), to: rate)
        timeline.reset(landing: 10_000_000_000)
        let outputs = Self.run(&timeline, input).outputs
        #expect(outputs.last?.value.isSkippable == false)
        #expect(outputs.dropLast().contains { $0.value.isSkippable })
        timeline.reset(landing: nil)
        #expect(Self.run(&timeline, input).outputs.allSatisfy { !$0.value.isSkippable }, "Only for that generation")
    }
}
