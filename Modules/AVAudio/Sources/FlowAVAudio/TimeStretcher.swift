import Accelerate
import AudioToolbox
import FlowModuleAPI

/// `AUNewTimePitch` rendered from the source node's block rather than as a graph node, so a rate change never reconnects
/// or restarts the engine (docs/architecture/audio.md#playback-speed).
///
/// Only the Audio render thread renders, resets, and sets the rate, so `AudioUnitReset` never races `AudioUnitRender`.
/// Holds no Swift references: the render thread uses it without reference counting. Measured (`TimeStretcherTests`): at
/// rate 1 the unit is a bit-exact delay of `delay` frames, and its latency at rate r is `fixedLatency + lookAhead / r`.
struct TimeStretcher: ~Copyable {
    /// Most output frames per render; larger requests are split.
    static let maximumFrames = 4096
    /// Most input frames the unit pulls at once (rate 4 pulls 4096 per 1024 output frames).
    static let maximumInputFrames = 4 * maximumFrames

    let channelCount: Int
    /// Latency at rate 1, in frames: the pre-roll on entering, and the history played back on leaving.
    let delay: Int
    private let unit: AudioUnit
    private let fixedLatency: Double
    private let lookAhead: Double
    /// Planar output of one render.
    private let output: UnsafeMutablePointer<Float>
    private let outputList: UnsafeMutableAudioBufferListPointer
    /// Interleaved samples of one pull, and planar ones for a unit that supplies no input buffers.
    let input: UnsafeMutablePointer<Float>
    private let inputPlanar: UnsafeMutablePointer<Float>
    /// Ring of the last `delay` interleaved input frames.
    private let history: UnsafeMutablePointer<Float>

    /// Control plane. `pull` feeds the unit; it runs on the render thread with `refCon`.
    init(format: PCMFormat, pull: AURenderCallback, refCon: UnsafeMutableRawPointer) throws(AVAudioEngineOutputError) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_FormatConverter, componentSubType: kAudioUnitSubType_NewTimePitch,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        )
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance
        else { throw .timeStretchUnavailable }
        let channels = format.channelCount
        // The unit takes only planar samples.
        var stream = AudioStreamBasicDescription(
            mSampleRate: Double(format.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0
        )
        var maximumFrames = UInt32(Self.maximumFrames)
        var callback = AURenderCallbackStruct(inputProc: pull, inputProcRefCon: refCon)
        let streamSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &stream, streamSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &stream, streamSize) == noErr,
              AudioUnitSetProperty(
                  unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximumFrames, UInt32(MemoryLayout<UInt32>.size)
              ) == noErr,
              AudioUnitSetProperty(
                  unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)
              ) == noErr,
              AudioUnitInitialize(unit) == noErr
        else {
            AudioComponentInstanceDispose(unit)
            throw .timeStretchUnavailable
        }
        // Two rates fix both terms of the latency.
        let atOne = Self.latency(of: unit, rate: 1, sampleRate: format.sampleRate)
        let atTwo = Self.latency(of: unit, rate: 2, sampleRate: format.sampleRate)
        Self.setRate(1, of: unit)

        self.unit = unit
        channelCount = channels
        delay = Int(atOne.rounded())
        lookAhead = 2 * (atOne - atTwo)
        fixedLatency = atOne - lookAhead
        output = .allocate(capacity: channels * Self.maximumFrames)
        outputList = AudioBufferList.allocate(maximumBuffers: channels)
        input = .allocate(capacity: channels * Self.maximumInputFrames)
        inputPlanar = .allocate(capacity: channels * Self.maximumInputFrames)
        history = .allocate(capacity: channels * max(delay, 1))
        history.initialize(repeating: 0, count: channels * max(delay, 1))
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        output.deallocate()
        free(outputList.unsafeMutablePointer)
        input.deallocate()
        inputPlanar.deallocate()
        history.deallocate()
    }

    /// The unit's reported latency at `rate`, in frames. Leaves the unit at `rate`.
    static func latency(of unit: AudioUnit, rate: Double, sampleRate: Int) -> Double {
        setRate(rate, of: unit)
        var seconds: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &seconds, &size) == noErr else { return 0 }
        return seconds * Double(sampleRate)
    }

    private static func setRate(_ rate: Double, of unit: AudioUnit) {
        AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, Float(rate), 0)
    }

    /// Frames from pulling an input frame until it is output, at `rate`.
    func latency(rate: Double) -> Double {
        fixedLatency + lookAhead / rate
    }

    /// Reported by the unit; for tests.
    func reportedLatency(rate: Double, sampleRate: Int) -> Double {
        Self.latency(of: unit, rate: rate, sampleRate: sampleRate)
    }

    // MARK: Render thread

    func setRate(_ rate: Double) {
        Self.setRate(rate, of: unit)
    }

    func reset() {
        AudioUnitReset(unit, kAudioUnitScope_Global, 0)
    }

    /// Renders `frames` (≤ `maximumFrames`) planar frames at `sampleTime`, pulling input through `pull`.
    func render(frames: Int, sampleTime: Int64) -> OSStatus {
        for channel in 0..<channelCount {
            outputList[channel] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<Float>.size), mData: output + channel * Self.maximumFrames
            )
        }
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = Float64(sampleTime)
        timestamp.mFlags = .sampleTimeValid
        return AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frames), outputList.unsafeMutablePointer)
    }

    /// Interleaves the last render's `frames` frames into `destination`.
    func copyOutput(into destination: UnsafeMutablePointer<Float>, frames: Int) {
        if channelCount == 1 {
            destination.update(from: output, count: frames)
            return
        }
        var split = DSPSplitComplex(realp: output, imagp: output + Self.maximumFrames)
        destination.withMemoryRebound(to: DSPComplex.self, capacity: frames) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(frames)) }
    }

    /// Deinterleaves `frames` frames of `input` into the unit's input buffers, supplying them if the unit did not.
    func deliverInput(to list: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        for channel in 0..<min(channelCount, buffers.count) {
            if buffers[channel].mData == nil { buffers[channel].mData = UnsafeMutableRawPointer(inputPlanar + channel * Self.maximumInputFrames) }
            buffers[channel].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
        }
        guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        if channelCount == 1 {
            left.update(from: input, count: frames)
            return
        }
        guard buffers.count > 1, let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        var split = DSPSplitComplex(realp: left, imagp: right)
        input.withMemoryRebound(to: DSPComplex.self, capacity: frames) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(frames)) }
    }

    /// Appends `frames` frames of `input` to the history ring whose next write is at `end`; returns the new `end`.
    func record(frames: Int, end: Int) -> Int {
        guard delay > 0 else { return 0 }
        let kept = min(frames, delay)
        var source = input + (frames - kept) * channelCount
        var end = end
        var left = kept
        while left > 0 {
            let count = min(left, delay - end)
            (history + end * channelCount).update(from: source, count: count * channelCount)
            source += count * channelCount
            end = (end + count) % delay
            left -= count
        }
        return end
    }

    /// Copies `frames` interleaved history frames starting `offset` frames after the oldest, with the next write at `end`.
    func copyHistory(into destination: UnsafeMutablePointer<Float>, offset: Int, frames: Int, end: Int) {
        var destination = destination
        var position = (end + offset) % delay
        var left = frames
        while left > 0 {
            let count = min(left, delay - position)
            destination.update(from: history + position * channelCount, count: count * channelCount)
            destination += count * channelCount
            position = (position + count) % delay
            left -= count
        }
    }
}
