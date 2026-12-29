public import FlowMedia
public import FlowModuleAPI
import Foundation
public import Synchronization

/// Plays like `AVAudioEngineOutput` on a device, on its own thread standing in for the Core Audio IO thread:
/// paced by `hostClock`, each buffer heard one IO period plus `latency` after it is pulled, and a device sample clock
/// that keeps running while stopped (sample time jumps across stop and start). Passes through the burst formats in
/// `passthrough`, as a device over HDMI would.
public final class MockAudioOutputFactory: AudioOutputFactory, Sendable {
    public let id: String
    public let outputs = Mutex<[MockAudioOutput]>([])
    /// Host time lags by the time spent stopped, as `AVAudioEngine` reports after `pause()` and `start()`.
    public let staleHostTime: Bool
    public let failsToMake: Bool
    /// Burst formats the device takes; change it, then `MockAudioOutput.changeDevice(to:)`, to switch devices.
    public let passthrough: Mutex<[PCMFormat]>
    /// Outputs keep every sample they pull in `MockAudioOutput.captured`.
    public let captures: Bool
    /// The session's: with a virtual one, outputs pull only as it advances (`MockAudioOutput.nextPull`).
    public let hostClock: any HostClock

    public init(
        id: String = "mock-audio-output",
        staleHostTime: Bool = false,
        failsToMake: Bool = false,
        passthrough: [PCMFormat] = [],
        captures: Bool = false,
        hostClock: any HostClock = SystemHostClock()
    ) {
        self.id = id
        self.staleHostTime = staleHostTime
        self.failsToMake = failsToMake
        self.passthrough = Mutex(passthrough)
        self.captures = captures
        self.hostClock = hostClock
    }

    public func make(source: any AudioRenderSource, preferred: PCMFormat) throws -> any AudioOutput {
        if failsToMake { throw MockError(description: "no output device") }
        let format = preferred.passthrough == nil ? PCMFormat(sampleRate: 48_000, channelCount: 2) : preferred
        let output = MockAudioOutput(source: source, format: format, staleHostTime: staleHostTime, captures: captures, hostClock: hostClock)
        outputs.withLock { $0.append(output) }
        return output
    }

    public func supportsPassthrough(_ format: PCMFormat) -> Bool {
        passthrough.withLock { $0.contains(format) }
    }

    public var last: MockAudioOutput? { outputs.withLock { $0.last } }
}

public final class MockAudioOutput: AudioOutput, Sendable {
    /// One IO period per pull.
    public static let period: Int64 = 10_000_000
    /// Device and safety-offset latency reported with each buffer.
    public static let latency: Int64 = 5_000_000

    public var format: PCMFormat { formats.withLock { $0.current } }
    /// `format`, and the device's, which `updateFormat()` adopts.
    private let formats: Mutex<(current: PCMFormat, device: PCMFormat)>
    private let source: any AudioRenderSource
    private let staleHostTime: Bool
    private let running = Atomic<Bool>(false)
    private let wake = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    /// Device sample clock: sample time and host time when the last run stopped, and the total time stopped.
    private struct DeviceClock {
        var sampleTime: Int64 = 0
        var stoppedAt: HostTime?
        var stopped: Int64 = 0
    }

    private let deviceClock = Mutex(DeviceClock())
    /// Peak magnitude of the last pull (`Float` bits).
    private let peakBits = Atomic<UInt32>(0)
    public let rate = Mutex<Double>(1)
    public let flushes = Atomic<Int>(0)
    public let pulls = Atomic<Int>(0)
    /// Pulls that returned audio (not silence).
    public let audiblePulls = Atomic<Int>(0)
    /// Every sample pulled, if the factory `captures`.
    public let captured = Mutex<[Float]>([])
    private let captures: Bool
    private let hostClock: any HostClock
    /// `nextPull` in nanoseconds; 0 for `nil`.
    private let nextPullBits = Atomic<UInt64>(0)

    init(source: any AudioRenderSource, format: PCMFormat, staleHostTime: Bool, captures: Bool, hostClock: any HostClock) {
        self.source = source
        formats = Mutex((format, format))
        self.staleHostTime = staleHostTime
        self.captures = captures
        self.hostClock = hostClock
    }

    /// When the next buffer is due: the output pulled everything due before. `nil` until the first pull after `start()`
    /// and once stopped.
    public var nextPull: HostTime? {
        let nanoseconds = nextPullBits.load(ordering: .acquiring)
        return nanoseconds == 0 ? nil : HostTime(nanoseconds: nanoseconds)
    }

    public func start() throws {
        guard !running.exchange(true, ordering: .acquiringAndReleasing) else { return }
        while wake.wait(timeout: .now()) == .success {}
        let thread = Thread { [self] in pullLoop() }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Returns once the pull thread has exited, like `AVAudioEngine.stop()`: no pulls after it returns.
    public func stop() {
        guard running.exchange(false, ordering: .acquiringAndReleasing) else { return }
        wake.signal()
        exited.wait()
    }

    public func updateFormat() -> PCMFormat {
        precondition(!running.load(ordering: .acquiring), "updateFormat() while running")
        return formats.withLock { formats in
            formats.current = formats.device
            return formats.current
        }
    }

    /// Switches to a device that takes `format`; plays the current format until `updateFormat()`.
    public func changeDevice(to format: PCMFormat) {
        formats.withLock { $0.device = format }
        source.outputFormatDidChange()
    }

    public func flush() { flushes.wrappingAdd(1, ordering: .relaxed) }
    public func setRate(_ rate: Double) { self.rate.withLock { $0 = rate } }
    public var peak: Float { Float(bitPattern: peakBits.load(ordering: .relaxed)) }

    private func pullLoop() {
        let format = format
        let frames = format.sampleRate * Int(Self.period) / 1_000_000_000
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: frames * format.channelCount)
        var deadline = hostClock.now()
        var (sampleTime, stopped) = deviceClock.withLock { device in
            let stopped = device.stoppedAt.map { deadline.nanoseconds(since: $0) } ?? 0
            device.stopped += stopped
            return (device.sampleTime + stopped * Int64(format.sampleRate) / 1_000_000_000, device.stopped)
        }
        if !staleHostTime { stopped = 0 }
        while running.load(ordering: .acquiring) {
            let rate = rate.withLock { $0 }
            let stamp = AudioTimestamp(hostTime: deadline.advanced(by: Self.period - stopped), sampleTime: sampleTime, latency: Self.latency)
            if source.render(into: buffer, frameCount: frames, timestamp: stamp) {
                audiblePulls.wrappingAdd(1, ordering: .relaxed)
            }
            let pulled = UnsafeBufferPointer(start: buffer, count: frames * format.channelCount)
            if captures { captured.withLock { $0.append(contentsOf: pulled) } }
            let peak = pulled.reduce(0) { max($0, abs($1)) }
            peakBits.store(peak.bitPattern, ordering: .relaxed)
            pulls.wrappingAdd(1, ordering: .relaxed)
            sampleTime += Int64(frames)
            // Absolute deadlines: consumption matches the rate however late each wakeup is.
            deadline = deadline.advanced(by: Int64(Double(Self.period) / rate))
            nextPullBits.store(deadline.nanoseconds, ordering: .releasing)
            // Again if the time has not come: a virtual clock may stand still.
            while running.load(ordering: .acquiring) {
                let wait = deadline.nanoseconds(since: hostClock.now())
                guard wait > 0 else { break }
                _ = wake.wait(timeout: .now() + .nanoseconds(Int(wait)))
            }
        }
        buffer.deallocate()
        deviceClock.withLock { device in
            device.sampleTime = sampleTime
            device.stoppedAt = hostClock.now()
        }
        nextPullBits.store(0, ordering: .releasing)
        exited.signal()
    }
}
