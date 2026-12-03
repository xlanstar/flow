@testable import FlowVapourSynth
import CVapourSynth
import FlowMedia
import Synchronization
import Testing

@Suite(.enabled(if: (try? installedVapourSynth.get()) != nil, vapourSynthSkipReason))
struct FrameExchangeTests {
    let api: UnsafePointer<VSAPI>
    let exchange: FrameExchange
    let core: OpaquePointer

    init() throws {
        api = try installedVapourSynth.get().api
        core = try #require(api.pointee.createCore(0))
        exchange = FrameExchange(api: api)
        exchange.finishEvaluation(isRetimed: false)
    }

    /// Adds inputs `0..<count`.
    private func add(_ count: Int) throws {
        var format = VSVideoFormat()
        _ = api.pointee.getVideoFormatByID(&format, UInt32(pfYUV420P8.rawValue), core)
        let input = FrameExchange.Input(pts: .zero, duration: FrameRate(30).frameDuration, geometry: .identity, generation: 0)
        for _ in 0..<count {
            let frame = try #require(api.pointee.newVideoFrame(&format, 16, 16, nil, core))
            exchange.add(FrameExchange.Frame(pointer: frame), input, keepsTiming: false)
        }
    }

    private func take(_ n: Int) -> String? {
        switch exchange.input(n) {
        case .success(let frame):
            api.pointee.freeFrame(frame)
            return nil
        case .failure(let failure):
            return failure.message
        }
    }

    /// Requests output `n` with the lookahead, as the graph does, and adds and takes its input.
    private func play(_ outputs: Range<Int>) throws {
        for n in outputs {
            exchange.state.withLock { state in
                state.position = n
                state.requested = n + VapourSynthGraph.lookahead
            }
            try add(1)
            #expect(take(n) == nil)
        }
    }

    private var window: Int {
        exchange.state.withLock { $0.window }
    }

    /// A script reading each input once keeps only the inputs of the outputs requested ahead.
    @Test func keepsTheOutputsRequestedAheadAtFirst() throws {
        try play(0..<20)
        #expect(window == VapourSynthGraph.lookahead)
        #expect(take(15) == "input 15 left the window of \(VapourSynthGraph.lookahead) frames")
        #expect(take(16) == nil)
        exchange.releaseFrames()
        api.pointee.freeCore(core)
    }

    /// Inputs pulled past the outputs requested, as a temporal filter asks for them, keep as many behind.
    @Test func growsWithInputsPulledAhead() throws {
        exchange.state.withLock { $0.requested = VapourSynthGraph.lookahead }
        try add(VapourSynthGraph.lookahead + 3)
        #expect(window == VapourSynthGraph.lookahead + 2 * 3)
        #expect(take(0) == nil)
        try add(FrameExchange.maxInputWindow)
        #expect(window == FrameExchange.maxInputWindow, "At most the window SegmentRequirements declares")
        exchange.releaseFrames()
        api.pointee.freeCore(core)
    }

    /// A request coming back to an input keeps inputs that far behind, and the outputs requested ahead beyond.
    @Test func growsWithRequestsComingBack() throws {
        try play(0..<10)
        #expect(take(6) == nil, "Served again, 3 behind the latest input")
        #expect(window == 3 + 1 + VapourSynthGraph.lookahead)
        try play(10..<20)
        #expect(take(12) == nil)
        exchange.releaseFrames()
        api.pointee.freeCore(core)
    }

    /// Retimed outputs do not follow the input numbers: the most from the start.
    @Test func retimedGraphsKeepTheMost() throws {
        exchange.finishEvaluation(isRetimed: true)
        try add(FrameExchange.maxInputWindow + 4)
        #expect(window == FrameExchange.maxInputWindow)
        #expect(take(3) == "input 3 left the window of \(FrameExchange.maxInputWindow) frames")
        #expect(take(4) == nil)
        exchange.releaseFrames()
        api.pointee.freeCore(core)
    }

    @Test func answersPastTheEndWithTheLastInput() throws {
        try add(2)
        exchange.endInput()
        #expect(take(100) == nil)
        exchange.retire()
        #expect(take(1) == "the segment was reset")
        exchange.releaseFrames()
        api.pointee.freeCore(core)
    }
}
