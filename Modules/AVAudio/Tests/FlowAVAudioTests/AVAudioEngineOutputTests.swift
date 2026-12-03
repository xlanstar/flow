@testable import FlowAVAudio
import AudioToolbox
import AVFAudio
import CoreAudio
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Writes a constant per channel (`levels`, the first `channels` of them) and counts pulls.
final class ConstantSource: AudioRenderSource {
    let levels: [Float]
    /// Channels per frame, as the core's PCM format; set while the output is stopped.
    let channels: Atomic<Int>
    let pulls = Atomic<Int>(0)
    let frames = Atomic<Int>(0)
    let formatChanges = Atomic<Int>(0)
    let lastTimestamp = Mutex<AudioTimestamp?>(nil)

    init(levels: [Float]) {
        self.levels = levels
        channels = Atomic(levels.count)
    }

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        let channels = channels.load(ordering: .relaxed)
        for frame in 0..<frameCount {
            for channel in 0..<channels {
                buffer[frame * channels + channel] = levels[channel]
            }
        }
        pulls.wrappingAdd(1, ordering: .relaxed)
        frames.wrappingAdd(frameCount, ordering: .relaxed)
        lastTimestamp.withLock { $0 = timestamp }
        return true
    }

    func outputFormatDidChange() { formatChanges.wrappingAdd(1, ordering: .relaxed) }
}

/// Records each pull's timestamp and when the pull ran.
final class TimestampSource: AudioRenderSource {
    struct Pull {
        var timestamp: AudioTimestamp
        var frames: Int
        var pulledAt: HostTime
    }

    let pulls = Mutex<[Pull]>([])
    private let clock = SystemHostClock()

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        buffer.update(repeating: 0, count: frameCount * 2)
        let pulledAt = clock.now()
        pulls.withLock { $0.append(Pull(timestamp: timestamp, frames: frameCount, pulledAt: pulledAt)) }
        return false
    }

    func outputFormatDidChange() {}
}

/// Offline manual rendering: exercises the real graph and render block without an audio device or sound.
/// Serialized: outputs share the process-wide `AudioRenderSlots`.
@Suite(.serialized)
struct AVAudioEngineOutputTests {
    static let blockFrames: AVAudioFrameCount = 512

    func makeOutput(levels: [Float] = [0.25, -0.5]) throws -> (AVAudioEngineOutput, ConstantSource) {
        let source = ConstantSource(levels: levels)
        let output = try AVAudioEngineOutput(
            source: source, preferred: PCMFormat(sampleRate: 48_000, channelCount: levels.count), manualRenderingFrames: Self.blockFrames
        )
        return (output, source)
    }

    /// Renders `blocks` blocks; returns the last one, or `nil` once rendering fails (engine stopped).
    func render(_ output: AVAudioEngineOutput, blocks: Int = 4) throws -> AVAudioPCMBuffer? {
        let engine = output.engine
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: Self.blockFrames))
        for _ in 0..<blocks {
            guard engine.isRunning, (try? engine.renderOffline(Self.blockFrames, to: buffer)) == .success else { return nil }
        }
        return buffer
    }

    @Test func formatIsInterleavedStereoAtMost() throws {
        let (stereo, _) = try makeOutput()
        #expect(stereo.format == PCMFormat(sampleRate: 48_000, channelCount: 2))
        let source = ConstantSource(levels: Array(repeating: 0, count: 6))
        let surround = try AVAudioEngineOutput(source: source, preferred: PCMFormat(sampleRate: 44_100, channelCount: 6), manualRenderingFrames: 512)
        #expect(surround.format.channelCount == 2, "Decoder downmixes; the output stays stereo")
    }

    @Test func renderBlockDeliversInterleavedSamples() throws {
        let (output, source) = try makeOutput()
        try output.start()
        let buffer = try #require(try render(output))
        let samples = try #require(buffer.floatChannelData)[0]
        #expect(buffer.format.isInterleaved)
        #expect(buffer.frameLength == Self.blockFrames)
        #expect(samples[200] == 0.25)
        #expect(samples[201] == -0.5)
        let pulled = source.frames.load(ordering: .relaxed)
        #expect(pulled == 4 * Int(Self.blockFrames))
        let timestamp = try #require(source.lastTimestamp.withLock { $0 })
        #expect(timestamp.sampleTime + Int64(Self.blockFrames) == Int64(pulled), "Sample time runs continuously from 0")
        #expect(timestamp.latency == 0)
    }

    @Test func stopEndsPulls() throws {
        let (output, source) = try makeOutput()
        try output.start()
        _ = try render(output)
        output.stop()
        let pulls = source.pulls.load(ordering: .relaxed)
        #expect(try render(output) == nil, "A stopped engine does not render")
        #expect(source.pulls.load(ordering: .relaxed) == pulls)

        // Restart resumes pulling.
        try output.start()
        #expect(try render(output) != nil)
        #expect(source.pulls.load(ordering: .relaxed) > pulls)
    }

    @Test func disabledStateOutputsSilenceWithoutPulling() throws {
        let source = ConstantSource(levels: [1])
        let slot = try #require(AudioRenderSlots.acquire())
        defer { AudioRenderSlots.release(slot) }
        let state = try AudioRenderState(source: source, format: PCMFormat(sampleRate: 48_000, channelCount: 1), slot: slot)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer { samples.deallocate() }
        samples.initialize(repeating: 9, count: 64)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 256, mData: samples))
        var stamp = AudioTimeStamp()
        var silence: ObjCBool = false
        state.disable()
        #expect(state.render(silence: &silence, timestamp: &stamp, frameCount: 64, output: &list) == noErr)
        #expect(source.pulls.load(ordering: .relaxed) == 0)
        #expect(silence.boolValue)
        #expect(samples[63] == 0)

        state.enabled.store(true, ordering: .sequentiallyConsistent)
        silence = false
        #expect(state.render(silence: &silence, timestamp: &stamp, frameCount: 64, output: &list) == noErr)
        #expect(source.pulls.load(ordering: .relaxed) == 1)
        #expect(!silence.boolValue)
        #expect(samples[63] == 1)
        #expect(state.render(silence: &silence, timestamp: &stamp, frameCount: 65, output: &list) == kAudioUnitErr_TooManyFramesToProcess)
    }

    @Test func slotsAreReleased() throws {
        for _ in 0..<(AudioRenderSlots.count * 2) {
            let (output, _) = try makeOutput()
            try output.start()
            #expect(try render(output, blocks: 1) != nil)
        }
    }

    /// Nodes besides the output node, and whether the source reaches it interleaved.
    func graph(_ output: AVAudioEngineOutput) -> (nodes: [String], interleaved: Bool) {
        let engine = output.engine
        let nodes = engine.attachedNodes.filter { $0 !== engine.outputNode }.map { String(describing: type(of: $0)) }.sorted()
        return (nodes, engine.outputNode.inputFormat(forBus: 0).isInterleaved)
    }

    @Test func sourceConnectsStraightToDeviceAtEveryRate() throws {
        let (output, _) = try makeOutput()
        #expect(graph(output).nodes == ["AVAudioSourceNode"], "No mixer and no time-stretch node")
        #expect(graph(output).interleaved)
        output.setRate(1.5)
        #expect(graph(output).nodes == ["AVAudioSourceNode"])
    }

    @Test func rateChangesApplyWithoutStoppingTheEngine() throws {
        let (output, source) = try makeOutput()
        try output.start()
        _ = try render(output)
        for rate in [1.5, 2, 1, 2, 1] {
            output.setRate(rate)
            #expect(output.engine.isRunning)
            let before = source.frames.load(ordering: .relaxed)
            let buffer = try #require(try render(output, blocks: 40), "Renders after switching to \(rate)")
            let ratio = Double(source.frames.load(ordering: .relaxed) - before) / Double(40 * Int(Self.blockFrames))
            if rate == 1 {
                // Back to pulling straight after the stretcher's delay, which the drain repays without pulling.
                #expect(ratio < 1)
                #expect(try #require(buffer.floatChannelData)[0][201] == -0.5)
            } else {
                #expect(ratio > rate * 0.95, "Pulled \(ratio)x at rate \(rate)")
            }
        }
        #expect(graph(output).nodes == ["AVAudioSourceNode"])
        output.stop()
        output.setRate(1.5)
        try output.start()
        let before = source.frames.load(ordering: .relaxed)
        #expect(try render(output) != nil)
        #expect(source.frames.load(ordering: .relaxed) > before, "Set while stopped")
    }

    @Test func rateTimeStretches() throws {
        let (output, source) = try makeOutput()
        output.setRate(2)
        try output.start()
        _ = try render(output, blocks: 40)
        let pulled = Double(source.frames.load(ordering: .relaxed))
        let rendered = Double(40 * Int(Self.blockFrames))
        // About twice as many frames as rendered, plus the unit's pre-roll and look-ahead.
        #expect(pulled / rendered > 1.9 && pulled / rendered < 2.6, "Pulled \(pulled) frames for \(rendered) rendered")
        // Offline there is no device latency, only the stretcher's.
        #expect(try #require(source.lastTimestamp.withLock { $0 }).latency > 50_000_000)

        output.flush()
        output.setRate(1)
        output.flush()
        #expect(try render(output) != nil)
    }

    /// A device with another rate and fewer channels; offline, the manual rendering format stands in for it.
    @Test(arguments: [1, 1.5])
    func deviceFormatChangeIsReportedThenAdopted(rate: Double) throws {
        let (output, source) = try makeOutput()
        output.setRate(rate)
        try output.start()
        _ = try render(output)
        output.stop()
        let engine = output.engine
        let device = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: true))
        try engine.enableManualRenderingMode(.offline, format: device, maximumFrameCount: Self.blockFrames)

        try output.start()
        #expect(source.formatChanges.load(ordering: .relaxed) == 1)
        #expect(output.format == PCMFormat(sampleRate: 48_000, channelCount: 2), "Old format until the core adopts the new one")
        #expect(try render(output) != nil, "The output unit converts meanwhile")
        output.stop()

        #expect(output.updateFormat() == PCMFormat(sampleRate: 44_100, channelCount: 1))
        #expect(output.format == PCMFormat(sampleRate: 44_100, channelCount: 1))
        #expect(engine.outputNode.inputFormat(forBus: 0).sampleRate == 44_100)
        source.channels.store(1, ordering: .relaxed)
        try output.start()
        let before = source.frames.load(ordering: .relaxed)
        let buffer = try #require(try render(output, blocks: 20))
        #expect(source.formatChanges.load(ordering: .relaxed) == 1)
        let ratio = Double(source.frames.load(ordering: .relaxed) - before) / Double(20 * Int(Self.blockFrames))
        if rate == 1 {
            #expect(ratio == 1, "Pulled at the device rate")
            #expect(try #require(buffer.floatChannelData)[0][201] == 0.25)
        } else {
            #expect(ratio > rate * 0.95, "Pulled \(ratio)x at rate \(rate)")
        }
        #expect(graph(output).nodes == ["AVAudioSourceNode"])
        #expect(output.updateFormat() == PCMFormat(sampleRate: 44_100, channelCount: 1), "Unchanged")
    }

    @Test func warmUpStartsNoOutput() {
        // Creates and drops an engine without starting it; nothing to observe but that it returns.
        AVAudioEngineOutput.warmUp()
    }

    @Test func deviceFormatFollowsHardwareRate() throws {
        // Creating does not start the device, so no sound; without hardware it falls back to the preferred rate.
        let output = try AVAudioEngineOutputFactory().make(source: ConstantSource(levels: [0, 0]), preferred: PCMFormat(sampleRate: 44_100, channelCount: 2))
        #expect(output.format.sampleRate > 0)
        #expect((1...2).contains(output.format.channelCount))
    }

    static var hasOutputDevice: Bool {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }

    /// Real device, silent source (offline rendering has no host time). After stop and start, each buffer is still heard
    /// after it is pulled; `AVAudioEngine.pause()` kept host time where it stopped, so the clock jumped by the pause.
    @Test(.enabled(if: hasOutputDevice))
    func hostTimeSurvivesStopAndStart() async throws {
        let source = TimestampSource()
        let output = try AVAudioEngineOutput(source: source, preferred: PCMFormat(sampleRate: 48_000, channelCount: 2))
        try output.start()
        try await Task.sleep(for: .milliseconds(150))
        output.stop()
        try await Task.sleep(for: .milliseconds(400))
        let before = source.pulls.withLock { $0.count }
        try output.start()
        try await Task.sleep(for: .milliseconds(150))
        output.stop()

        let pulls = source.pulls.withLock { $0 }
        #expect(before > 0)
        let resumed = pulls.dropFirst(before)
        try #require(!resumed.isEmpty)
        // Leaves the output within a few IO buffers after the pull, never before it (1 ms for timer jitter).
        let leads = resumed.map { Double($0.timestamp.hostTime.nanoseconds(since: $0.pulledAt)) / 1e6 }
        let range = try #require(leads.min()).rounded()...(try #require(leads.max())).rounded()
        #expect(range.lowerBound > -1 && range.upperBound < 100, "Host time \(range) ms from the pull")
        let first = try #require(resumed.first)
        let last = try #require(pulls[before - 1] as TimestampSource.Pull?)
        #expect(first.timestamp.sampleTime != last.timestamp.sampleTime + Int64(last.frames), "Sample time jumps, so the clock re-anchors")
    }

    /// While time-stretching, the stretcher pulls, and a flush drops its audio without restarting; the same holds.
    @Test(.enabled(if: hasOutputDevice))
    func hostTimeSurvivesFlush() async throws {
        let source = TimestampSource()
        let output = try AVAudioEngineOutput(source: source, preferred: PCMFormat(sampleRate: 48_000, channelCount: 2))
        output.setRate(1.5)
        try output.start()
        try await Task.sleep(for: .milliseconds(200))
        let before = source.pulls.withLock { $0.count }
        output.flush()
        try await Task.sleep(for: .milliseconds(150))
        output.stop()

        let resumed = source.pulls.withLock { $0 }.dropFirst(before)
        let leads = resumed.map { Double($0.timestamp.hostTime.nanoseconds(since: $0.pulledAt)) / 1e6 }
        let range = try #require(leads.min()).rounded()...(try #require(leads.max())).rounded()
        #expect(range.lowerBound > -1 && range.upperBound < 100, "Host time \(range) ms from the pull")
    }

    static func ioBufferFrames(_ output: AVAudioEngineOutput) throws -> UInt32 {
        let unit = try #require(output.engine.outputNode.audioUnit)
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        #expect(AudioUnitGetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, &size) == noErr)
        return frames
    }

    /// The IO buffer is set before the device starts, survives rate reconnects, and counts in the reported latency, as
    /// does time-stretching, also after a resume (the unit reports its latency only while prepared).
    @Test(.enabled(if: hasOutputDevice))
    func ioBufferIsSetAndCompensated() async throws {
        let source = TimestampSource()
        let output = try AVAudioEngineOutput(source: source, preferred: PCMFormat(sampleRate: 48_000, channelCount: 2))
        func latency() async throws -> Int64 {
            try await Task.sleep(for: .milliseconds(150))
            return try #require(source.pulls.withLock { $0.last }).timestamp.latency
        }
        let unit = try #require(output.engine.outputNode.audioUnit)
        let expected = try #require(OutputDevice(outputUnit: unit)).clampedBufferFrames(AVAudioEngineOutput.ioBufferFrames)
        try output.start()
        let direct = try await latency()
        #expect(try Self.ioBufferFrames(output) == expected)
        let buffer = Int64(expected) * 1_000_000_000 / Int64(output.format.sampleRate)
        #expect(direct >= buffer, "Latency \(direct) ns covers the IO buffer")

        output.setRate(1.5)
        let stretching = try await latency()
        #expect(stretching > direct + 10_000_000, "Adds time-stretch latency")
        output.stop()
        try output.start()
        #expect(try await latency() == stretching)

        output.setRate(1)
        let before = source.pulls.withLock { $0.count }
        // Pulls straight again once the stretcher's delay has played out.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await latency() == direct)
        output.stop()
        #expect(source.pulls.withLock { $0.count } > before, "Pulls resume after the reconnects")
        #expect(try Self.ioBufferFrames(output) == expected)
    }
}
