import AVFAudio
import CoreAudio
import FlowDiagnostics
public import FlowModuleAPI
import Foundation
import os
import Synchronization

/// `AudioOutputFactory` backed by `AVAudioEngine`.
struct AVAudioEngineOutputFactory: AudioOutputFactory {
    var id: String { "avaudio" }

    func make(source: any AudioRenderSource, preferred: PCMFormat) throws -> any AudioOutput {
        try AVAudioEngineOutput(source: source, preferred: preferred)
    }
}

/// `AVAudioSourceNode` (interleaved Float32) → device at every rate; other rates time-stretch inside the source node's
/// render block (`TimeStretcher`), so `setRate` and `flush` never touch the engine.
///
/// No mixer: the core applies volume (`AudioRenderSource`). The render block captures nothing (see `AudioRenderSlots`), so Swift
/// adds no reference counting on the render thread. The format matches the device rate so the decoder's resampler, off the
/// real-time thread, does the only rate conversion; channels are capped at stereo (the decoder downmixes). A device with
/// another rate or fewer channels is reported to the core, which adopts it with `updateFormat()`; until then the output
/// unit converts.
// @unchecked: AVAudioEngine is not Sendable. Every engine call and every `var` below runs under `control` (lifecycle calls
// and the configuration-change notification); `setRate`, `flush`, and `format` touch only `parameters` and
// `currentFormat`, so they never wait for a device call; the render block only touches `AudioRenderState`.
final class AVAudioEngineOutput: AudioOutput, @unchecked Sendable {
    /// Device IO buffer. Twice the usual 512-frame default halves IO cycles and their fixed cost; `updateLatency()`
    /// compensates the added 10 ms, so only pause and volume respond later.
    static let ioBufferFrames: UInt32 = 1024

    var format: PCMFormat { currentFormat.withLock { $0 } }

    private struct Control {
        var running = false
    }

    /// `PCMFormat` and the node format for it.
    private struct Stream {
        let format: PCMFormat
        /// Interleaved like the source and most device streams, so neither the source node nor the output unit converts.
        let interleaved: AVAudioFormat

        init(_ format: PCMFormat) throws {
            guard let interleaved = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(format.sampleRate),
                channels: AVAudioChannelCount(format.channelCount),
                interleaved: true
            ) else { throw AVAudioEngineOutputError.unsupportedFormat(format) }
            self.format = format
            self.interleaved = interleaved
        }
    }

    /// Internal for offline rendering in tests.
    let engine = AVAudioEngine()
    private let source: any AudioRenderSource
    private let preferred: PCMFormat
    private let slot: Int
    private var stream: Stream
    /// `stream.format`, readable without `control`.
    private let currentFormat: Mutex<PCMFormat>
    private let parameters = AudioRenderParameters()
    private var state: AudioRenderState
    private var sourceNode: AVAudioSourceNode
    private let manual: Bool
    private let control = Mutex(Control())
    private var observer: (any NSObjectProtocol)?

    /// Control plane.
    convenience init(source: any AudioRenderSource, preferred: PCMFormat) throws {
        try self.init(source: source, preferred: preferred, manualRenderingFrames: nil)
    }

    /// - Parameter manualRenderingFrames: Renders offline instead of to a device (tests); the maximum frames per render.
    init(source: any AudioRenderSource, preferred: PCMFormat, manualRenderingFrames: AVAudioFrameCount?) throws {
        manual = manualRenderingFrames != nil
        self.source = source
        self.preferred = preferred
        let stream = try Stream(Self.format(preferred: preferred, device: manual ? nil : engine.outputNode.outputFormat(forBus: 0)))
        self.stream = stream
        currentFormat = Mutex(stream.format)

        guard let slot = AudioRenderSlots.acquire() else { throw AVAudioEngineOutputError.tooManyOutputs }
        self.slot = slot
        do {
            (state, sourceNode) = try Self.makeSource(stream, source: source, slot: slot, parameters: parameters)
        } catch {
            AudioRenderSlots.release(slot)
            throw error
        }
        // Fully initialized: `deinit` releases the slot if anything below throws.
        if let manualRenderingFrames {
            try engine.enableManualRenderingMode(.offline, format: stream.interleaved, maximumFrameCount: manualRenderingFrames)
        }
        engine.attach(sourceNode)
        connect()
        applyIOBuffer()
        engine.prepare()

        let center = NotificationCenter.default
        observer = center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.configurationChanged()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        state.disable()
        engine.stop()
        AudioRenderSlots.release(slot)
    }

    /// The format closest to `preferred` that `device` takes: its rate, stereo at most (the decoder downmixes,
    /// docs/codecs.md#audio), and no more channels than it has. Without a device, `preferred` capped at stereo.
    static func format(preferred: PCMFormat, device: AVAudioFormat?) -> PCMFormat {
        var rate = preferred.sampleRate
        var channels = min(preferred.channelCount, 2)
        if let device {
            if device.sampleRate > 0 { rate = Int(device.sampleRate) }
            if device.channelCount > 0 { channels = min(channels, Int(device.channelCount)) }
        }
        return PCMFormat(sampleRate: rate, channelCount: max(channels, 1))
    }

    /// A render state for `stream`, bound to `slot`, and the source node whose block reaches it.
    private static func makeSource(
        _ stream: Stream, source: any AudioRenderSource, slot: Int, parameters: AudioRenderParameters
    ) throws -> (AudioRenderState, AVAudioSourceNode) {
        let state = try AudioRenderState(source: source, format: stream.format, slot: slot, parameters: parameters)
        AudioRenderSlots.bind(state)
        return (state, AVAudioSourceNode(format: stream.interleaved, renderBlock: AudioRenderSlots.block(slot)))
    }

    // MARK: AudioOutput

    func start() throws {
        try control.withLock { control in
            guard !control.running else { return }
            // The device may have changed while stopped, without a configuration-change notification.
            reportFormatChange()
            try startEngine()
            control.running = true
        }
    }

    func updateFormat() -> PCMFormat {
        control.withLock { control in
            let format = deviceFormat()
            guard format != stream.format, let stream = try? Stream(format) else { return stream.format }
            var adopted = false
            whileStopped(control) {
                state.disable()
                // The source node converts from its own format, so the new format needs a new node and render state.
                guard let made = try? Self.makeSource(stream, source: source, slot: slot, parameters: parameters) else { return }
                engine.disconnectNodeOutput(sourceNode)
                engine.detach(sourceNode)
                self.stream = stream
                currentFormat.withLock { $0 = stream.format }
                (state, sourceNode) = made
                engine.attach(sourceNode)
                connect()
                adopted = true
            }
            return adopted ? format : self.stream.format
        }
    }

    func stop() {
        control.withLock { control in
            guard control.running else { return }
            control.running = false
            state.disable()
            // Not `pause()`: after it, the source node's host time resumes where it stopped and lags by the paused
            // duration, so the clock would jump ahead on resume. `stop()` also frees the IO resources while paused;
            // restarting costs about 1.5 ms more.
            engine.stop()
        }
    }

    func flush() {
        // Only the time-stretcher holds audio; the render thread drops it on its next buffer.
        parameters.flushes.wrappingAdd(1, ordering: .releasing)
    }

    /// Any thread; blocks. The first output unit in a process loads the audio HAL and plug-ins (about 65 ms on an M4 Max,
    /// 4 ms afterwards); call early so the first output does not pay it. Opens no device IO.
    static func warmUp() {
        // The engine must outlive the call: its nodes do not retain it, and a released engine leaves `outputNode` spinning.
        let engine = AVAudioEngine()
        withExtendedLifetime(engine) { _ = engine.outputNode.outputFormat(forBus: 0) }
    }

    func setRate(_ rate: Double) {
        // The render thread applies it on its next buffer, without a gap.
        parameters.rate.store(rate.bitPattern, ordering: .relaxed)
    }

    // MARK: Graph

    /// Under `control`, with the engine stopped.
    private func connect() {
        // Never touch `mainMixerNode`: reading it creates and connects a mixer.
        engine.connect(sourceNode, to: engine.outputNode, format: stream.interleaved)
    }

    /// Under `control`. Runs `body` with the engine stopped, restarting it if it was playing; sample time jumps, so the
    /// render source re-anchors the clock.
    private func whileStopped(_ control: Control, _ body: () -> Void) {
        let restart = control.running && engine.isRunning
        if restart { state.disable() }
        // Not `pause()` (see `stop()`). Also when not running: a graph change on a prepared engine renders nothing.
        engine.stop()
        body()
        guard restart else { return }
        do {
            try startEngine()
        } catch {
            log.failure(.error, "engine restart failed", error)
        }
    }

    /// Under `control`, with the engine stopped.
    private func startEngine() throws {
        applyIOBuffer()
        engine.prepare()
        updateLatency()
        state.enabled.store(true, ordering: .sequentiallyConsistent)
        do {
            try engine.start()
        } catch {
            state.disable()
            throw error
        }
    }

    // MARK: Device

    /// Engine stopped. Re-applied before each start: a new device starts with its own buffer size.
    private func applyIOBuffer() {
        guard !manual, let unit = engine.outputNode.audioUnit, let device = OutputDevice(outputUnit: unit),
              let frames = device.bufferFramesToSet(Self.ioBufferFrames)
        else { return }
        // Changed on a prepared output unit, IO starts but never pulls; `stop()` unprepares it.
        engine.stop()
        device.setBufferFrames(frames, outputUnit: unit)
    }

    /// Under `control`, engine prepared. Device, stream, safety offset, and IO buffer; the render state adds time-stretch
    /// (docs/architecture/engine.md#clock-and-av-sync).
    private func updateLatency() {
        var seconds = 0.0
        if !manual {
            seconds += engine.outputNode.presentationLatency
            if let unit = engine.outputNode.audioUnit, let device = OutputDevice(outputUnit: unit) {
                seconds += device.latency
            }
        }
        state.latency.store(Int64(seconds * 1e9), ordering: .relaxed)
    }

    /// Under `control`. The device format: the output node's, or offline the manual rendering format.
    private func deviceFormat() -> PCMFormat {
        Self.format(preferred: preferred, device: manual ? engine.manualRenderingFormat : engine.outputNode.outputFormat(forBus: 0))
    }

    /// Under `control`. Tells the core if the device takes another format; it calls `updateFormat()`.
    private func reportFormatChange() {
        if deviceFormat() != stream.format { source.outputFormatDidChange() }
    }

    /// Notification thread. The engine stopped itself (device or format change); resume on the new device, in the old
    /// format until the core calls `updateFormat()`: until then nodes stay connected in it and the output unit converts.
    private func configurationChanged() {
        control.withLock { control in
            reportFormatChange()
            guard control.running, !engine.isRunning else {
                updateLatency()
                return
            }
            do {
                try startEngine()
            } catch {
                log.failure(.error, "restart after configuration change failed", error)
            }
        }
    }
}

enum AVAudioEngineOutputError: Error, Sendable, Equatable {
    case unsupportedFormat(PCMFormat)
    /// More live outputs than render slots (`AudioRenderSlots.count`).
    case tooManyOutputs
    /// `AUNewTimePitch` could not be created or configured.
    case timeStretchUnavailable
}

let log = FlowLog.logger(module: "FlowAVAudio")

/// The output unit's current device.
struct OutputDevice {
    let id: AudioObjectID

    init?(outputUnit: AudioUnit) {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioUnitGetProperty(outputUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size) == noErr,
              device != kAudioObjectUnknown
        else { return nil }
        id = device
    }

    /// Seconds of safety offset and IO buffer; `presentationLatency` covers device and stream latency.
    var latency: Double {
        guard let rate = property(kAudioDevicePropertyNominalSampleRate, as: Float64.self), rate > 0 else { return 0 }
        let safety = property(kAudioDevicePropertySafetyOffset, as: UInt32.self) ?? 0
        let buffer = property(kAudioDevicePropertyBufferFrameSize, as: UInt32.self) ?? 0
        return Double(safety + buffer) / rate
    }

    /// `frames` clamped to the device's range (Bluetooth devices may cap below `ioBufferFrames`).
    func clampedBufferFrames(_ frames: UInt32) -> UInt32 {
        guard let range = property(kAudioDevicePropertyBufferFrameSizeRange, as: AudioValueRange.self) else { return frames }
        return UInt32(min(max(Double(frames), range.mMinimum), range.mMaximum))
    }

    /// `frames` clamped to the device's range, or `nil` if the buffer already has that size.
    func bufferFramesToSet(_ frames: UInt32) -> UInt32? {
        let frames = clampedBufferFrames(frames)
        return property(kAudioDevicePropertyBufferFrameSize, as: UInt32.self) == frames ? nil : frames
    }

    /// Sets the IO buffer through the output unit, which must not be initialized.
    func setBufferFrames(_ frames: UInt32, outputUnit: AudioUnit) {
        var frames = frames
        let status = AudioUnitSetProperty(
            outputUnit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size)
        )
        if status != noErr { log.publish(.error, "setting IO buffer to \(frames) frames failed: \(status)") }
    }

    private func property<Value>(_ selector: AudioObjectPropertySelector, as _: Value.Type) -> Value? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<Value>.size)
        let value = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, value) == noErr else { return nil }
        return value.pointee
    }
}

/// Registers `AVAudioEngineOutputFactory`.
public final class AVAudioModule: FlowModule {
    public static let id = "dev.lanstar.flow.avaudio"
    public static let name = "AVAudio"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(AVAudioEngineOutputFactory())
        // Pays the output unit's first-use cost while the app is still launching, not when the first file opens (PERF-02).
        Task(priority: .userInitiated) { @concurrent in AVAudioEngineOutput.warmUp() }
    }

    @MainActor
    public func deactivate() {}
}
