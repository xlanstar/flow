@testable import FlowCoreAudio
import CoreAudio
import Darwin
import Synchronization

/// A HAL with devices in memory: the exclusive output claims, renders through, and restores them as it would real ones.
/// `run(frames:)` calls the started IO proc as the device's IO thread would; `notify()` calls the listeners.
final class FakeAudioHardware: AudioHardware, Sendable {
    struct Device {
        var isAlive = true
        var hogMode: pid_t = -1
        /// `nil` if mixing cannot be changed.
        var mixing: Bool? = true
        var streams: [AudioStreamID]
    }

    struct Stream {
        var available: [AudioStreamRangedDescription]
        var format: AudioStreamBasicDescription
    }

    // @unchecked: `clientData` points to the render state, which the output keeps alive while IO runs.
    struct RunningIO: @unchecked Sendable {
        let device: AudioObjectID
        let proc: AudioDeviceIOProc
        let clientData: UnsafeMutableRawPointer
    }

    struct State: Sendable {
        var defaultDevice: AudioObjectID?
        var devices: [AudioObjectID: Device] = [:]
        var streams: [AudioStreamID: Stream] = [:]
        var io: RunningIO?
        var listeners: [Int: @Sendable () -> Void] = [:]
        var nextListener = 0
        /// Fail the next `setPhysicalFormat`, or every `startIO`.
        var failsFormat = false
        var failsIO = false
        /// HAL calls that change a device, in order.
        var changes: [String] = []
    }

    static let ownPID: pid_t = 4242
    static let otherPID: pid_t = 99

    let processID = FakeAudioHardware.ownPID
    let state: Mutex<State>

    init(_ state: State) {
        self.state = Mutex(state)
    }

    /// The default device 10 with one output stream (100): mixable PCM and the IEC 60958 AC-3 format for 48 kHz stereo,
    /// set to 48 kHz Float32 PCM.
    static func hdmi() -> FakeAudioHardware {
        FakeAudioHardware(State(
            defaultDevice: 10,
            devices: [10: Device(streams: [100]), 20: Device(streams: [200])],
            streams: [
                100: Stream(available: [.pcmFloat(48_000), .ac3(48_000)], format: AudioStreamRangedDescription.pcmFloat(48_000).mFormat),
                200: Stream(available: [.pcmFloat(48_000)], format: AudioStreamRangedDescription.pcmFloat(48_000).mFormat),
            ]
        ))
    }

    func device(_ id: AudioObjectID) -> Device { state.withLock { $0.devices[id, default: Device(isAlive: false, streams: [])] } }
    func stream(_ id: AudioStreamID) -> Stream? { state.withLock { $0.streams[id] } }
    var changes: [String] { state.withLock { $0.changes } }
    var isRunning: Bool { state.withLock { $0.io != nil } }

    /// Calls every listener, as the HAL does after a property changes.
    func notify() {
        for listener in state.withLock({ Array($0.listeners.values) }) {
            listener()
        }
    }

    /// One IO cycle of `frames` frames at `sampleTime` on the started IO proc, into one `channels`-channel buffer per
    /// stream; returns the buffers' 16-bit words.
    func run(frames: Int, channels: Int = 2, streams: Int = 1, sampleTime: Double = 0) -> [[Int16]] {
        guard let io = state.withLock({ $0.io }) else { return [] }
        let byteCount = frames * channels * MemoryLayout<Int16>.size
        let list = AudioBufferList.allocate(maximumBuffers: streams)
        defer { free(list.unsafeMutablePointer) }
        let storage = (0..<streams).map { _ in UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16) }
        defer { storage.forEach { $0.deallocate() } }
        for index in 0..<streams {
            memset(storage[index], 0x55, byteCount)
            list[index] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(byteCount), mData: storage[index])
        }
        var time = AudioTimeStamp()
        time.mSampleTime = sampleTime
        time.mHostTime = 1_000_000
        time.mFlags = [.sampleTimeValid, .hostTimeValid]
        var now = time
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(input.unsafeMutablePointer) }
        _ = io.proc(io.device, &now, input.unsafePointer, &now, list.unsafeMutablePointer, &time, io.clientData)
        return storage.map { Array(UnsafeBufferPointer(start: $0.assumingMemoryBound(to: Int16.self), count: frames * channels)) }
    }

    // MARK: AudioHardware

    func defaultOutputDevice() -> AudioObjectID? { state.withLock { $0.defaultDevice } }
    func isAlive(_ device: AudioObjectID) -> Bool { state.withLock { $0.devices[device]?.isAlive ?? false } }
    func outputStreams(of device: AudioObjectID) -> [AudioStreamID] { state.withLock { $0.devices[device]?.streams ?? [] } }
    func availablePhysicalFormats(of stream: AudioStreamID) -> [AudioStreamRangedDescription] {
        state.withLock { $0.streams[stream]?.available ?? [] }
    }

    func physicalFormat(of stream: AudioStreamID) -> AudioStreamBasicDescription? { state.withLock { $0.streams[stream]?.format } }

    func setPhysicalFormat(_ format: AudioStreamBasicDescription, of stream: AudioStreamID) throws(HALError) {
        try state.withLock { state throws(HALError) in
            if state.failsFormat {
                state.failsFormat = false
                throw HALError(operation: "setting the physical format", status: kAudioHardwareUnspecifiedError)
            }
            state.streams[stream]?.format = format
            state.changes.append("format \(stream) \(fourCharacterCode(format.mFormatID))")
        }
    }

    func hogMode(of device: AudioObjectID) -> pid_t { state.withLock { $0.devices[device]?.hogMode ?? -1 } }

    func setHogMode(_ owner: pid_t, of device: AudioObjectID) throws(HALError) {
        state.withLock { state in
            state.devices[device]?.hogMode = owner
            state.changes.append("hog \(device) \(owner)")
        }
    }

    func mixing(of device: AudioObjectID) -> Bool? { state.withLock { $0.devices[device]?.mixing } }

    func setMixing(_ mixing: Bool, of device: AudioObjectID) throws(HALError) {
        state.withLock { state in
            state.devices[device]?.mixing = mixing
            state.changes.append("mixing \(device) \(mixing)")
        }
    }

    func outputLatency(of _: AudioObjectID, stream _: AudioStreamID) -> Int64 { 5_000_000 }

    func startIO(on device: AudioObjectID, _ proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer) throws(HALError) -> AudioDeviceIOProcID {
        try state.withLock { state throws(HALError) in
            guard !state.failsIO else { throw HALError(operation: "starting IO", status: kAudioHardwareNotRunningError) }
            state.io = RunningIO(device: device, proc: proc, clientData: clientData)
            state.changes.append("start \(device)")
        }
        return proc
    }

    func stopIO(_: AudioDeviceIOProcID, on device: AudioObjectID) {
        state.withLock { state in
            state.io = nil
            state.changes.append("stop \(device)")
        }
    }

    func observe(device _: AudioObjectID, stream _: AudioStreamID, _ handler: @escaping @Sendable () -> Void) -> Int {
        state.withLock { state in
            state.nextListener += 1
            state.listeners[state.nextListener] = handler
            return state.nextListener
        }
    }

    func endObservation(_ observation: Int) {
        _ = state.withLock { $0.listeners.removeValue(forKey: observation) }
    }
}

extension AudioStreamRangedDescription {
    /// Mixable Float32 stereo PCM, as built-in speakers list.
    static func pcmFloat(_ rate: Double, channels: UInt32 = 2) -> Self {
        ranged(kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, rate: rate, channels: channels, bits: 32)
    }

    /// IEC 60958 framed AC-3, as S/PDIF and HDMI drivers list it.
    static func ac3(_ rate: Double, channels: UInt32 = 2) -> Self {
        ranged(
            kAudioFormat60958AC3, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable,
            rate: rate, channels: channels, bits: 16
        )
    }

    /// 16-bit integer PCM; non-mixable unless `mixable`.
    static func pcm16(_ rate: Double, channels: UInt32 = 2, mixable: Bool = false) -> Self {
        let flags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | (mixable ? 0 : kAudioFormatFlagIsNonMixable)
        return ranged(kAudioFormatLinearPCM, flags, rate: rate, channels: channels, bits: 16)
    }

    static func ranged(_ id: AudioFormatID, _ flags: AudioFormatFlags, rate: Double, channels: UInt32, bits: UInt32) -> Self {
        let bytes = channels * bits / 8
        return AudioStreamRangedDescription(
            mFormat: AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: id, mFormatFlags: flags, mBytesPerPacket: bytes, mFramesPerPacket: 1,
                mBytesPerFrame: bytes, mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0
            ),
            mSampleRateRange: AudioValueRange(mMinimum: rate, mMaximum: rate)
        )
    }
}
