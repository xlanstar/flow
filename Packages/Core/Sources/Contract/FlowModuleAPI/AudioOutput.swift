public import FlowMedia

public protocol AudioOutputFactory: Sendable {
    var id: String { get }
    /// Control plane. Once started, the output pulls `source` on the Audio render thread.
    /// - Parameter preferred: The track's rate and channel count; choose the closest format the device takes.
    /// With `preferred.passthrough` set, only after `supportsPassthrough(preferred)`; the output then adopts exactly it.
    func make(source: any AudioRenderSource, preferred: PCMFormat) throws -> any AudioOutput
    /// Control plane. Whether the current device plays the bursts of `format` (`passthrough` set) unaltered, e.g. over
    /// HDMI to a receiver that decodes them (PLAY-16). Default `false`.
    func supportsPassthrough(_ format: PCMFormat) -> Bool
}

extension AudioOutputFactory {
    public func supportsPassthrough(_ format: PCMFormat) -> Bool { false }
}

/// Plays PCM pulled from the core and reports when it is heard (docs/architecture/engine.md#clock-and-av-sync).
///
/// Lifecycle methods (`updateFormat`, `start`, `stop`) may block on the device; the core calls them one at a time, off the
/// main actor (docs/architecture/engine.md#thread-model). `setRate` and `flush` may run concurrently with them and must not
/// wait for them; `format` likewise, from any thread.
/// While stopped, the output must not call `source` or wake any thread (PERF-04).
public protocol AudioOutput: AnyObject {
    /// Format `source` delivers and decoders resample to; changes only in `updateFormat()`.
    var format: PCMFormat { get }
    /// Lifecycle, while stopped. Adopts the format closest to `make`'s `preferred` that the current device takes, so
    /// decoders resample to it and the core resamples only to follow the display (docs/architecture/audio.md#audio-graph);
    /// returns the new `format`.
    func updateFormat() -> PCMFormat
    /// Lifecycle. Starts pulling `source`.
    func start() throws
    /// Lifecycle. Stops pulling; samples already pulled may be discarded.
    func stop()
    /// Control plane, after a seek. Discards audio buffered inside the output (time-stretch, converters).
    /// Returns at once: does not stop the device; the sample time jumps where audio is dropped.
    func flush()
    /// Control plane. Playback rate; time-stretch so pitch is preserved. 1 = normal speed.
    /// Returns at once and applies within an IO cycle: does not stop the device, drop, or repeat samples. A passthrough
    /// output plays at 1 and ignores it; the core leaves passthrough for any other rate.
    func setRate(_ rate: Double)
}

/// Implemented by the core: the consumer end of the PCM ring.
public protocol AudioRenderSource: AnyObject, Sendable {
    /// Audio render thread (hard real-time; lock-, allocation-, and wait-free).
    ///
    /// Fills exactly `frameCount` interleaved frames of `AudioOutput.format`, writing silence where nothing is due.
    /// Volume is already applied; the output plays the samples as they are. Silence is also valid between passthrough
    /// bursts.
    /// - Returns: `false` if the whole buffer is silence.
    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool

    /// Any thread but the Audio render thread; returns at once. The device now takes a format other than
    /// `AudioOutput.format` (e.g. another sample rate): the core calls `updateFormat()` on the control plane. Until then
    /// the output keeps delivering `format`. Extra calls are harmless.
    func outputFormatDidChange()
}

/// When the first frame of a `render` buffer is heard.
public struct AudioTimestamp: Sendable, Equatable {
    /// Host time at which the first frame leaves the output unit (`AudioTimeStamp.mHostTime`).
    public var hostTime: HostTime
    /// Running frame count of pulls from this source; a jump means frames were lost.
    public var sampleTime: Int64
    /// Nanoseconds from `hostTime` until the frame is audible: device, stream, safety offset, buffer,
    /// and time-stretch latency. Re-query after a device change.
    public var latency: Int64

    public init(hostTime: HostTime, sampleTime: Int64, latency: Int64) {
        self.hostTime = hostTime
        self.sampleTime = sampleTime
        self.latency = latency
    }

    /// Host time at which the first frame is heard.
    public var presentationTime: HostTime { hostTime.advanced(by: latency) }
}
