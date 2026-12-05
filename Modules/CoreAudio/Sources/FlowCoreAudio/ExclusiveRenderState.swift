import CoreAudio
import Darwin
import FlowMedia
import FlowModuleAPI

/// What the IO proc touches on the device's IO thread (hard real-time; docs/architecture/audio.md#render): pulls bursts
/// from `source` into `scratch` and writes each sample back as the 16-bit word it carries. No locks, allocation, logging,
/// or reference counting: the proc reaches this state through an unretained pointer.
// @unchecked: `source`, `channelCount`, `streamIndex`, `latency`, and `scratch` are fixed at init; `timeline` belongs to
// the IO thread, and the output creates the state before starting IO and releases it after stopping it.
final class ExclusiveRenderState: @unchecked Sendable {
    /// Frames per pull from `source`; longer IO buffers take several.
    static let scratchFrames = 2048

    let source: any AudioRenderSource
    let channelCount: Int
    /// The output buffer of the claimed stream; the IO proc silences the others.
    let streamIndex: Int
    /// Nanoseconds from an IO cycle's output time until its first frame is heard.
    let latency: Int64
    private let scratch: UnsafeMutablePointer<Float>
    private var timeline: OutputTimeline

    init(source: any AudioRenderSource, format: PCMFormat, streamIndex: Int, latency: Int64) {
        self.source = source
        channelCount = format.channelCount
        self.streamIndex = streamIndex
        self.latency = latency
        scratch = .allocate(capacity: Self.scratchFrames * format.channelCount)
        timeline = OutputTimeline(sampleRate: Double(format.sampleRate))
        // Resolve the lazily initialized host timebase now, not on the IO thread.
        _ = SystemHostClock()
    }

    deinit {
        scratch.deallocate()
    }

    /// IO thread. Fills the claimed stream's buffer, which starts at `outputTime`, and silences any other.
    @inline(__always)
    func render(_ output: UnsafeMutablePointer<AudioBufferList>, at outputTime: AudioTimeStamp) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        for index in buffers.indices where index != streamIndex {
            if let data = buffers[index].mData { memset(data, 0, Int(buffers[index].mDataByteSize)) }
        }
        guard streamIndex < buffers.count, let data = buffers[streamIndex].mData else { return noErr }
        let words = data.assumingMemoryBound(to: Int16.self)
        let frames = Int(buffers[streamIndex].mDataByteSize) / (MemoryLayout<Int16>.size * channelCount)
        timeline.begin(
            hostTime: HostTime(machAbsoluteTime: outputTime.mFlags.contains(.hostTimeValid) ? outputTime.mHostTime : mach_absolute_time()),
            outputTime: outputTime.mFlags.contains(.sampleTimeValid) ? Int64(outputTime.mSampleTime) : nil,
            frames: frames,
            latency: latency
        )
        var done = 0
        while done < frames {
            let count = min(frames - done, Self.scratchFrames)
            let timestamp = timeline.pull(frames: count, latencyFrames: Double(done))
            // Silence between bursts is zeros either way.
            _ = source.render(into: scratch, frameCount: count, timestamp: timestamp)
            Self.words(from: scratch, count: count * channelCount, into: words + done * channelCount)
            done += count
        }
        return noErr
    }

    /// `Float(word) / 32768` back to `word` (`PCMFormat.passthrough`); anything else, which a packer never writes, is
    /// clamped, and NaN becomes -32768, without trapping.
    @inline(__always)
    static func words(from samples: UnsafePointer<Float>, count: Int, into words: UnsafeMutablePointer<Int16>) {
        for index in 0..<count {
            let scaled = samples[index] * 32_768
            words[index] = scaled >= 32_767 ? .max : scaled > -32_768 ? Int16(scaled) : .min
        }
    }
}

/// The IO proc: renders through the `ExclusiveRenderState` that `clientData` points to, unretained.
let exclusiveIOProc: AudioDeviceIOProc = { _, _, _, _, output, outputTime, clientData in
    guard let clientData else { return noErr }
    return Unmanaged<ExclusiveRenderState>.fromOpaque(clientData)._withUnsafeGuaranteedRef { $0.render(output, at: outputTime.pointee) }
}
