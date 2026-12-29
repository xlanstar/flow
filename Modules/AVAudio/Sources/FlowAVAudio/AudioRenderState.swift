import AudioToolbox
import AVFAudio
import Darwin
import FlowMedia
import FlowModuleAPI
import Synchronization

/// What `setRate` and `flush` set: shared by an output's render states, so neither waits for a lifecycle call that replaces
/// the state (`updateFormat`).
final class AudioRenderParameters: Sendable {
    /// Playback rate (`Double` bits).
    let rate = Atomic<UInt64>(1.0.bitPattern)
    /// Incremented by `flush`.
    let flushes = Atomic<UInt32>(0)
}

/// What the render block touches on the Audio render thread (hard real-time).
///
/// Only calls `source` (lock- and allocation-free by contract) and the stretcher, loads atomics, and does arithmetic: no
/// locks, allocation, logging, or reference counting. `timeline` stamps every pull from `source`; `stretch` decides
/// whether a buffer is pulled straight or through the time-stretcher (docs/architecture/audio.md#playback-speed).
// @unchecked: `source`, `channelCount`, `slot`, `stretch`, and `parameters` are immutable references or values; the
// control plane touches only atomics; everything else, including the state `stretch` refers to, belongs to the render
// thread.
final class AudioRenderState: @unchecked Sendable {
    let source: any AudioRenderSource
    let channelCount: Int
    let slot: Int
    let stretch: TimeStretchState
    /// Control plane. Nanoseconds from the render timestamp until the first frame is heard, without time-stretch.
    let latency = Atomic<Int64>(0)
    /// Control plane clears it in `stop`; the block outputs silence without calling `source` while it is clear.
    let enabled = Atomic<Bool>(false)
    let parameters: AudioRenderParameters

    // Render thread.
    private var timeline: OutputTimeline
    private var seenFlushes: UInt32 = 0

    init(
        source: any AudioRenderSource, format: PCMFormat, slot: Int, parameters: AudioRenderParameters = AudioRenderParameters()
    ) throws(AVAudioEngineOutputError) {
        self.source = source
        channelCount = format.channelCount
        self.slot = slot
        self.parameters = parameters
        // A new state starts with an empty stretcher: earlier flushes have nothing to drop.
        seenFlushes = parameters.flushes.load(ordering: .acquiring)
        timeline = OutputTimeline(sampleRate: Double(format.sampleRate))
        // The callback finds this state through its slot, as the render block does.
        guard let refCon = UnsafeMutableRawPointer(bitPattern: slot + 1) else { throw .timeStretchUnavailable }
        stretch = try TimeStretchState(TimeStretcher(format: format, pull: stretcherPull, refCon: refCon))
        // Resolve the lazily initialized host timebase now, not on the first render.
        _ = SystemHostClock()
    }

    /// Control plane. After it returns, `source` is not called until `enabled` is set again.
    func disable() {
        enabled.store(false, ordering: .sequentiallyConsistent)
        AudioRenderSlots.waitForIdle(slot)
    }

    /// Audio render thread.
    @inline(__always)
    func render(
        silence: UnsafeMutablePointer<ObjCBool>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AVAudioFrameCount,
        output: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        guard let data = output.pointee.mBuffers.mData else { return noErr }
        let frames = Int(frameCount)
        let samples = data.assumingMemoryBound(to: Float.self)
        let capacity = Int(output.pointee.mBuffers.mDataByteSize) / (MemoryLayout<Float>.size * channelCount)
        guard frames <= capacity else { return kAudioUnitErr_TooManyFramesToProcess }
        guard enabled.load(ordering: .sequentiallyConsistent) else {
            samples.update(repeating: 0, count: frames * channelCount)
            silence.pointee = true
            return noErr
        }
        beginCycle(timestamp.pointee, frames: frames)
        if !fill(samples, frames: frames) { silence.pointee = true }
        return noErr
    }

    /// Takes the buffer's host time, device latency, and discontinuities, and applies a flush.
    @inline(__always)
    private func beginCycle(_ stamp: AudioTimeStamp, frames: Int) {
        timeline.begin(
            hostTime: HostTime(machAbsoluteTime: stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time()),
            outputTime: stamp.mFlags.contains(.sampleTimeValid) ? Int64(stamp.mSampleTime) : nil,
            frames: frames,
            latency: latency.load(ordering: .relaxed)
        )
        let flushes = parameters.flushes.load(ordering: .acquiring)
        guard flushes != seenFlushes else { return }
        seenFlushes = flushes
        // The stretcher's audio is dropped: lost from the source as from the output.
        timeline.skip(stretch.flush())
    }

    /// Fills `frames` interleaved frames; `false` if they are silence.
    @inline(__always)
    private func fill(_ samples: UnsafeMutablePointer<Float>, frames: Int) -> Bool {
        let rate = Double(bitPattern: parameters.rate.load(ordering: .relaxed))
        var audible = false
        var done = 0
        while done < frames {
            let destination = samples + done * channelCount
            guard stretch.isDirect else {
                let count = stretch.render(into: destination, frames: frames - done, at: done, rate: rate)
                if count > 0 {
                    audible = true
                    done += count
                }
                continue
            }
            if rate != 1 {
                stretch.enter(at: done)
                continue
            }
            if pull(into: destination, frames: frames - done, latencyFrames: Double(done)) { audible = true }
            done = frames
        }
        return audible
    }

    /// Pulls `frames` frames into `buffer`; the first is heard `latencyFrames` output frames after the device latency.
    @inline(__always)
    private func pull(into buffer: UnsafeMutablePointer<Float>, frames: Int, latencyFrames: Double) -> Bool {
        source.render(into: buffer, frameCount: frames, timestamp: timeline.pull(frames: frames, latencyFrames: latencyFrames))
    }

    /// The stretcher's input callback.
    @inline(__always)
    fileprivate func feedStretcher(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) -> OSStatus {
        guard frames <= TimeStretcher.maximumInputFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        _ = pull(into: stretch.stretcher.input, frames: frames, latencyFrames: stretch.inputLatencyFrames)
        stretch.fed(list, frames: frames)
        return noErr
    }
}

/// The time-stretch state machine of one render state (docs/architecture/audio.md#playback-speed). Render thread only.
///
/// At rate 1 the render state pulls the source straight into the output (`isDirect`). Otherwise it renders through the
/// stretcher: entering resets it and pre-rolls its delay at rate 1, so output continues at the next frame; back at rate 1,
/// once the unit is a pure delay, it plays the delayed frames from history and returns to direct. Neither loses or repeats
/// a frame.
final class TimeStretchState {
    private enum Mode: Equatable {
        case direct
        case stretching
        /// Playing the stretcher's delayed frames from history; `remaining` of `delay` left.
        case draining(remaining: Int)
    }

    let stretcher: TimeStretcher
    private var mode = Mode.direct
    /// Rate the stretcher is set to, and output frames rendered since it became 1.
    private var stretchRate = 1.0
    private var framesAtOne = 0
    private var stretcherTime: Int64 = 0
    private var historyEnd = 0
    // The current render, for the stretcher's pulls.
    private var outputOffset = 0
    private var pulledInRender = 0
    private var prerolling = false

    init(_ stretcher: consuming TimeStretcher) {
        self.stretcher = stretcher
    }

    var isDirect: Bool { mode == .direct }

    /// Drops the stretcher's audio; returns the frames dropped, which the source had already supplied.
    func flush() -> Int {
        guard mode != .direct else { return 0 }
        mode = .direct
        return stretcher.delay
    }

    /// Resets the stretcher and pre-rolls its delay at rate 1: its next output frame is the next source frame, heard at
    /// output offset `offset`.
    func enter(at offset: Int) {
        stretcher.reset()
        setStretchRate(1)
        prerolling = true
        pulledInRender = 0
        var left = stretcher.delay
        while left > 0 {
            let count = min(left, TimeStretcher.maximumFrames)
            _ = renderStretcher(frames: count, at: offset)
            left -= count
        }
        prerolling = false
        framesAtOne = stretcher.delay
        mode = .stretching
    }

    /// Renders up to `frames` frames into `destination` at output offset `offset`, stretched or from history; returns
    /// the count, 0 after returning to direct.
    func render(into destination: UnsafeMutablePointer<Float>, frames: Int, at offset: Int, rate: Double) -> Int {
        switch mode {
        case .direct:
            return 0
        case .stretching:
            if rate != stretchRate { setStretchRate(rate) }
            if stretchRate == 1, framesAtOne >= stretcher.delay {
                // A pure delay now: its pending output is the history.
                mode = .draining(remaining: stretcher.delay)
                return 0
            }
            let count = min(frames, TimeStretcher.maximumFrames)
            if renderStretcher(frames: count, at: offset) {
                stretcher.copyOutput(into: destination, frames: count)
            } else {
                destination.update(repeating: 0, count: count * stretcher.channelCount)
            }
            if stretchRate == 1 { framesAtOne += count }
            return count
        case .draining(let remaining):
            let count = min(remaining, frames)
            stretcher.copyHistory(into: destination, offset: stretcher.delay - remaining, frames: count, end: historyEnd)
            mode = count == remaining ? .direct : .draining(remaining: remaining - count)
            return count
        }
    }

    /// Output frames into the buffer at which the stretcher's next pull is heard: pre-roll frames come out at rate 1 from
    /// the render's offset; later ones after the unit's latency at its rate.
    @inline(__always)
    var inputLatencyFrames: Double {
        prerolling
            ? Double(outputOffset + pulledInRender)
            : Double(outputOffset) + stretcher.latency(rate: stretchRate) + Double(pulledInRender) / stretchRate
    }

    /// `frames` pulled into `stretcher.input`: records them and hands them to the unit.
    @inline(__always)
    func fed(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        pulledInRender += frames
        historyEnd = stretcher.record(frames: frames, end: historyEnd)
        stretcher.deliverInput(to: list, frames: frames)
    }

    private func setStretchRate(_ rate: Double) {
        stretcher.setRate(rate)
        stretchRate = rate
        framesAtOne = 0
    }

    /// Renders `frames` stretched frames that start at output offset `offset` into the stretcher's output.
    private func renderStretcher(frames: Int, at offset: Int) -> Bool {
        outputOffset = offset
        if !prerolling { pulledInRender = 0 }
        let status = stretcher.render(frames: frames, sampleTime: stretcherTime)
        stretcherTime &+= Int64(frames)
        return status == noErr
    }
}

/// Feeds the stretcher of the state in slot `refCon − 1`; capture-free like the render blocks.
private let stretcherPull: AURenderCallback = { refCon, _, _, _, frameCount, list in
    guard let list else { return kAudio_ParamError }
    return AudioRenderSlots.withState(Int(bitPattern: refCon) - 1) { $0.feedStretcher(list, frames: Int(frameCount)) } ?? kAudio_ParamError
}

/// Process-wide slots that connect capture-free render blocks to their `AudioRenderState`.
///
/// A capturing closure would be retained and released by Swift's closure-to-block thunk on every render; each slot has its
/// own capture-free block that finds its state here instead.
enum AudioRenderSlots {
    static let count = 8
    /// `Unmanaged<AudioRenderState>` bits; 0 = free.
    private static let states: InlineArray<8, Atomic<UInt>> = InlineArray { _ in Atomic(0) }
    /// Set while a block runs, so the control plane can wait it out (Dekker-style with `states` and `enabled`).
    private static let rendering: InlineArray<8, Atomic<Bool>> = InlineArray { _ in Atomic(false) }

    /// Control plane. Reserves a free slot, or `nil` if all are taken.
    static func acquire() -> Int? {
        // Initialize both lazily created globals here, not on the render thread.
        _ = rendering[0].load(ordering: .relaxed)
        let busy = UInt(1)
        for index in 0..<count where states[index].compareExchange(expected: 0, desired: busy, ordering: .acquiringAndReleasing).exchanged {
            return index
        }
        return nil
    }

    /// Control plane. Publishes `state` to its slot's block.
    static func bind(_ state: AudioRenderState) {
        states[state.slot].store(UInt(bitPattern: Unmanaged.passUnretained(state).toOpaque()), ordering: .sequentiallyConsistent)
    }

    /// Control plane. Detaches the slot and waits until its block no longer uses the state.
    static func release(_ slot: Int) {
        states[slot].store(1, ordering: .sequentiallyConsistent)
        waitForIdle(slot)
        states[slot].store(0, ordering: .releasing)
    }

    static func waitForIdle(_ slot: Int) {
        while rendering[slot].load(ordering: .sequentiallyConsistent) {
            sched_yield()
        }
    }

    /// Audio render thread, while the slot's block runs. Calls `body` with the slot's state, if bound.
    @inline(__always)
    static func withState<Result>(_ slot: Int, _ body: (AudioRenderState) -> Result) -> Result? {
        let bits = states[slot].load(ordering: .sequentiallyConsistent)
        guard bits > 1, let pointer = UnsafeRawPointer(bitPattern: bits) else { return nil }
        return Unmanaged<AudioRenderState>.fromOpaque(pointer)._withUnsafeGuaranteedRef(body)
    }

    /// Control plane. Capture-free block for `slot`.
    static func block(_ slot: Int) -> AVAudioSourceNodeRenderBlock {
        switch slot {
        case 0: { render(0, $0, $1, $2, $3) }
        case 1: { render(1, $0, $1, $2, $3) }
        case 2: { render(2, $0, $1, $2, $3) }
        case 3: { render(3, $0, $1, $2, $3) }
        case 4: { render(4, $0, $1, $2, $3) }
        case 5: { render(5, $0, $1, $2, $3) }
        case 6: { render(6, $0, $1, $2, $3) }
        default: { render(7, $0, $1, $2, $3) }
        }
    }

    /// Audio render thread.
    @inline(__always)
    static func render(
        _ slot: Int,
        _ silence: UnsafeMutablePointer<ObjCBool>,
        _ timestamp: UnsafePointer<AudioTimeStamp>,
        _ frameCount: AVAudioFrameCount,
        _ output: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        rendering[slot].store(true, ordering: .sequentiallyConsistent)
        defer { rendering[slot].store(false, ordering: .releasing) }
        let status = withState(slot) { $0.render(silence: silence, timestamp: timestamp, frameCount: frameCount, output: output) }
        if let status { return status }
        if let data = output.pointee.mBuffers.mData { memset(data, 0, Int(output.pointee.mBuffers.mDataByteSize)) }
        silence.pointee = true
        return noErr
    }
}
