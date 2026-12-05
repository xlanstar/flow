import CoreAudio
import Darwin

/// The Core Audio HAL calls the exclusive output makes. `SystemAudioHardware` makes them; tests substitute a device
/// model, so format selection, claiming, and restoring run without hardware.
///
/// Control plane, except that `startIO`'s proc runs on the device's IO thread.
protocol AudioHardware: Sendable {
    associatedtype Observation

    /// This process, as `hogMode(of:)` reports it.
    var processID: pid_t { get }
    func defaultOutputDevice() -> AudioObjectID?
    func isAlive(_ device: AudioObjectID) -> Bool
    /// In the order of the IO proc's output buffers.
    func outputStreams(of device: AudioObjectID) -> [AudioStreamID]
    func availablePhysicalFormats(of stream: AudioStreamID) -> [AudioStreamRangedDescription]
    func physicalFormat(of stream: AudioStreamID) -> AudioStreamBasicDescription?
    /// Returns once the stream reports `format`.
    func setPhysicalFormat(_ format: AudioStreamBasicDescription, of stream: AudioStreamID) throws(HALError)
    /// The process holding the device exclusively, or -1.
    func hogMode(of device: AudioObjectID) -> pid_t
    /// `processID` takes the device, -1 releases it.
    func setHogMode(_ owner: pid_t, of device: AudioObjectID) throws(HALError)
    /// Whether the device mixes its streams; `nil` if that cannot be changed.
    func mixing(of device: AudioObjectID) -> Bool?
    func setMixing(_ mixing: Bool, of device: AudioObjectID) throws(HALError)
    /// Nanoseconds from an IO cycle's output time until its first frame is heard: device and stream latency, safety
    /// offset, and IO buffer, as `FlowAVAudio` counts them.
    func outputLatency(of device: AudioObjectID, stream: AudioStreamID) -> Int64
    /// Creates and starts an IO proc that calls `proc` with `clientData` on the device's IO thread.
    func startIO(on device: AudioObjectID, _ proc: AudioDeviceIOProc, clientData: UnsafeMutableRawPointer) throws(HALError) -> AudioDeviceIOProcID
    /// Stops and destroys `proc`; it is not called after this returns.
    func stopIO(_ proc: AudioDeviceIOProcID, on device: AudioObjectID)
    /// Calls `handler` on a serial queue when the default output device, `device`'s hog mode or life, or `stream`'s
    /// physical format changes, until `endObservation`.
    func observe(device: AudioObjectID, stream: AudioStreamID, _ handler: @escaping @Sendable () -> Void) -> Observation
    func endObservation(_ observation: Observation)
}

/// A HAL call failed.
struct HALError: Error, Equatable, CustomStringConvertible {
    let operation: String
    let status: OSStatus

    var description: String { "\(operation) failed: \(fourCharacterCode(UInt32(bitPattern: status)))" }
}

/// `'abcd'` for a four-character code, else the number.
func fourCharacterCode(_ code: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
    guard bytes.allSatisfy({ (0x20..<0x7F).contains($0) }) else { return String(Int32(bitPattern: code)) }
    return "'" + String(decoding: bytes, as: UTF8.self) + "'"
}

extension AudioStreamBasicDescription {
    /// Same encoding, rate, channels, sample size, and mixability; a driver may add other flags to the format it was set
    /// to. Mixable PCM differs from its non-mixable twin: the HAL mixes it as Float32 and applies volume.
    func isSameFormat(as other: AudioStreamBasicDescription) -> Bool {
        mFormatID == other.mFormatID && mSampleRate == other.mSampleRate && mChannelsPerFrame == other.mChannelsPerFrame
            && mBitsPerChannel == other.mBitsPerChannel
            && mFormatFlags & kAudioFormatFlagIsNonMixable == other.mFormatFlags & kAudioFormatFlagIsNonMixable
    }
}
