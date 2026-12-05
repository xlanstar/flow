import CoreAudio
import Darwin
import Dispatch
import FlowDiagnostics
import os

/// `AudioHardware` on the Core Audio HAL.
struct SystemAudioHardware: AudioHardware {
    /// The listeners of one started output.
    struct Observation {
        let properties: [(object: AudioObjectID, address: AudioObjectPropertyAddress)]
        /// Kept as a block so removing passes the object that was added.
        let listener: @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void
    }

    /// Serial, so an output's listener never runs concurrently with itself.
    private static let listenerQueue = DispatchQueue(label: "Flow.CoreAudio", qos: .userInitiated)
    /// How long `setPhysicalFormat` waits for the device to switch: it does so asynchronously.
    private static let formatSwitchTimeout = Duration.milliseconds(500)

    let processID = getpid()

    func defaultOutputDevice() -> AudioObjectID? {
        let device: AudioObjectID? = Self.value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        return device == kAudioObjectUnknown ? nil : device
    }

    func isAlive(_ device: AudioObjectID) -> Bool {
        (Self.value(device, kAudioDevicePropertyDeviceIsAlive) as UInt32?).map { $0 != 0 } ?? false
    }

    func outputStreams(of device: AudioObjectID) -> [AudioStreamID] {
        Self.array(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
    }

    func availablePhysicalFormats(of stream: AudioStreamID) -> [AudioStreamRangedDescription] {
        Self.array(stream, kAudioStreamPropertyAvailablePhysicalFormats)
    }

    func physicalFormat(of stream: AudioStreamID) -> AudioStreamBasicDescription? {
        Self.value(stream, kAudioStreamPropertyPhysicalFormat)
    }

    func setPhysicalFormat(_ format: AudioStreamBasicDescription, of stream: AudioStreamID) throws(HALError) {
        try Self.set(stream, kAudioStreamPropertyPhysicalFormat, to: format, operation: "setting the physical format")
        let clock = ContinuousClock()
        let deadline = clock.now + Self.formatSwitchTimeout
        while physicalFormat(of: stream).map({ !$0.isSameFormat(as: format) }) ?? true {
            guard clock.now < deadline else {
                throw HALError(operation: "switching the physical format", status: kAudioHardwareUnspecifiedError)
            }
            usleep(10_000)
        }
    }

    func hogMode(of device: AudioObjectID) -> pid_t {
        Self.value(device, kAudioDevicePropertyHogMode) ?? -1
    }

    func setHogMode(_ owner: pid_t, of device: AudioObjectID) throws(HALError) {
        try Self.set(device, kAudioDevicePropertyHogMode, to: owner, operation: "setting hog mode")
    }

    func mixing(of device: AudioObjectID) -> Bool? {
        var address = Self.address(kAudioDevicePropertySupportsMixing)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue,
              let mixing: UInt32 = Self.value(device, kAudioDevicePropertySupportsMixing)
        else { return nil }
        return mixing != 0
    }

    func setMixing(_ mixing: Bool, of device: AudioObjectID) throws(HALError) {
        try Self.set(device, kAudioDevicePropertySupportsMixing, to: UInt32(mixing ? 1 : 0), operation: "setting mixing")
    }

    func outputLatency(of device: AudioObjectID, stream: AudioStreamID) -> Int64 {
        guard let rate: Float64 = Self.value(device, kAudioDevicePropertyNominalSampleRate), rate > 0 else { return 0 }
        let output = kAudioObjectPropertyScopeOutput
        let deviceFrames = [kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyBufferFrameSize]
            .map { (Self.value(device, $0, scope: output) as UInt32?) ?? 0 }
        let streamFrames: UInt32 = Self.value(stream, kAudioStreamPropertyLatency) ?? 0
        let frames = deviceFrames.reduce(Double(streamFrames)) { $0 + Double($1) }
        return Int64(frames / rate * 1e9)
    }

    func startIO(on device: AudioObjectID, _ proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer) throws(HALError) -> AudioDeviceIOProcID {
        var created: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, proc, clientData, &created)
        guard status == noErr, let created else { throw HALError(operation: "creating the IO proc", status: status) }
        let started = AudioDeviceStart(device, created)
        guard started == noErr else {
            AudioDeviceDestroyIOProcID(device, created)
            throw HALError(operation: "starting IO", status: started)
        }
        return created
    }

    func stopIO(_ proc: AudioDeviceIOProcID, on device: AudioObjectID) {
        for (operation, status) in [("stopping IO", AudioDeviceStop(device, proc)), ("destroying the IO proc", AudioDeviceDestroyIOProcID(device, proc))]
            where status != noErr {
            log.failure(.error, "device \(device)", HALError(operation: operation, status: status))
        }
    }

    func observe(device: AudioObjectID, stream: AudioStreamID, _ handler: @escaping @Sendable () -> Void) -> Observation {
        let observation = Observation(
            properties: [
                (AudioObjectID(kAudioObjectSystemObject), Self.address(kAudioHardwarePropertyDefaultOutputDevice)),
                (device, Self.address(kAudioDevicePropertyDeviceIsAlive)),
                (device, Self.address(kAudioDevicePropertyHogMode)),
                (stream, Self.address(kAudioStreamPropertyPhysicalFormat)),
            ],
            listener: { _, _ in handler() }
        )
        for (object, address) in observation.properties {
            var address = address
            let status = AudioObjectAddPropertyListenerBlock(object, &address, Self.listenerQueue, observation.listener)
            if status != noErr {
                log.failure(.error, "object \(object)", HALError(operation: "adding a listener", status: status))
            }
        }
        return observation
    }

    func endObservation(_ observation: Observation) {
        for (object, address) in observation.properties {
            var address = address
            let status = AudioObjectRemovePropertyListenerBlock(object, &address, Self.listenerQueue, observation.listener)
            if status != noErr {
                log.failure(.error, "object \(object)", HALError(operation: "removing a listener", status: status))
            }
        }
    }

    // MARK: Properties

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<Value>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Value? {
        var address = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<Value>.size)
        let value = UnsafeMutablePointer<Value>.allocate(capacity: 1)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, value) == noErr, size == MemoryLayout<Value>.size else { return nil }
        return value.pointee
    }

    private static func array<Element>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [Element] {
        var address = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        return Array(unsafeUninitializedCapacity: Int(size) / MemoryLayout<Element>.stride) { buffer, count in
            count = 0
            guard let base = buffer.baseAddress, AudioObjectGetPropertyData(object, &address, 0, nil, &size, base) == noErr else { return }
            count = min(Int(size) / MemoryLayout<Element>.stride, buffer.count)
        }
    }

    private static func set(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, to value: some Any, operation: String
    ) throws(HALError) {
        var address = address(selector)
        let status = withUnsafeBytes(of: value) { bytes in
            guard let base = bytes.baseAddress else { return kAudioHardwareBadPropertySizeError }
            return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(bytes.count), base)
        }
        guard status == noErr else { throw HALError(operation: operation, status: status) }
    }
}
