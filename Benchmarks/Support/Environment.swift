import CoreAudio
import CoreGraphics
import Foundation
import IOKit.ps

/// A benchmark precondition that failed, e.g. an invalid environment or a missing corpus file.
public struct BenchmarkFailure: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// Conditions that make results comparable (docs/benchmark.md#baseline-and-gates).
public enum Environment {
    /// Reasons results must not be compared; empty when valid. Offscreen targets record the display's state
    /// (`displayAsleep`, `screenLocked`) without failing; on-screen targets pass `display: true`. Targets that start
    /// audio output pass `audio: true`: other transports change its start time and IO cadence, e.g. Bluetooth ~270 ms.
    public static func invalidReasons(display: Bool = false, audio: Bool = false) -> [String] {
        var reasons: [String] = []
        let power = powerSourceType() ?? "unknown"
        if power != kIOPSACPowerValue {
            reasons.append("not on AC power (\(power))")
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            reasons.append("Low Power Mode is on")
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal != .nominal {
            reasons.append("thermal state is \(name(of: thermal))")
        }
        if let priority = demotedPriority() {
            reasons.append("process demoted to scheduling priority \(priority)")
        }
        if display, displayAsleep || screenLocked {
            reasons.append("display asleep or screen locked")
        }
        if audio, let output = audioOutputProblem() {
            reasons.append(output)
        }
        #if DEBUG
        reasons.append("debug build")
        #endif
        return reasons
    }

    /// Call from `Benchmark.setup` in every target: throws at once when invalid, e.g. heated by the preceding
    /// benchmarks or build, rather than waiting for the thermal state to return to nominal.
    public static func setUp(display: Bool = false, audio: Bool = false) throws(BenchmarkFailure) {
        if audio { log("audio output \(audioOutput.map(\.description) ?? "none")") }
        try check(display: display, audio: audio)
    }

    /// Gives the process the role of a frontmost app, so threads get the priorities they have in Flow.app; without a
    /// role, XNU caps userInteractive and userInitiated to default. Call from `Benchmark.setup`; throws when the role
    /// does not take effect (e.g. under a launchd daemon).
    public static func adoptForegroundRole() throws(BenchmarkFailure) {
        var policy = task_category_policy_data_t(role: TASK_FOREGROUND_APPLICATION)
        let count = mach_msg_type_number_t(MemoryLayout<task_category_policy_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_policy_set(mach_task_self_, task_policy_flavor_t(TASK_CATEGORY_POLICY), $0, count)
            }
        }
        // userInteractive's base priority 46, plus 1 in a frontmost app.
        let expected: Int32 = 47
        let priority = priority(of: .userInteractive)
        guard status != KERN_SUCCESS || priority != expected else { return }
        throw BenchmarkFailure(
            "foreground role not in effect: userInteractive priority \(priority.map(String.init) ?? "unknown"), "
                + "expected \(expected)"
        )
    }

    /// Throws when invalid.
    public static func check(display: Bool = false, audio: Bool = false) throws(BenchmarkFailure) {
        guard let message = failure(display: display, audio: audio) else { return }
        throw BenchmarkFailure(message)
    }

    /// Failure message when invalid.
    public static func failure(display: Bool = false, audio: Bool = false) -> String? {
        let reasons = invalidReasons(display: display, audio: audio)
        guard !reasons.isEmpty else { return nil }
        return "environment invalid: \(reasons.joined(separator: "; "))"
    }

    /// Whether the main display sleeps.
    public static var displayAsleep: Bool { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }

    /// Whether the login session is locked.
    public static var screenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The default audio output device.
    public struct AudioOutput: CustomStringConvertible, Sendable {
        public let name: String
        /// `kAudioDevicePropertyTransportType`, e.g. `kAudioDeviceTransportTypeBluetooth`.
        public let transport: UInt32

        public var builtIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }

        public var transportName: String {
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn: "built-in"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: "Bluetooth"
            case kAudioDeviceTransportTypeAirPlay: "AirPlay"
            case kAudioDeviceTransportTypeUSB: "USB"
            case kAudioDeviceTransportTypeHDMI: "HDMI"
            case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
            case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
            case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: "aggregate"
            case kAudioDeviceTransportTypeVirtual: "virtual"
            case kAudioDeviceTransportTypeUnknown: "unknown"
            default: "transport \(transport)"
            }
        }

        public var description: String { "\(name) (\(transportName))" }
    }

    /// The default output device, or nil without one.
    public static var audioOutput: AudioOutput? {
        var device = AudioObjectID(kAudioObjectUnknown)
        guard property(kAudioHardwarePropertyDefaultOutputDevice, of: AudioObjectID(kAudioObjectSystemObject), &device),
              device != kAudioObjectUnknown
        else { return nil }
        var transport = kAudioDeviceTransportTypeUnknown
        _ = property(kAudioDevicePropertyTransportType, of: device, &transport)
        var name: Unmanaged<CFString>?
        _ = property(kAudioObjectPropertyName, of: device, &name)
        return AudioOutput(name: name?.takeRetainedValue() as String? ?? "unknown", transport: transport)
    }

    private static func audioOutputProblem() -> String? {
        guard let output = audioOutput else { return "no default audio output" }
        return output.builtIn ? nil : "audio output \(output) is not built-in"
    }

    private static func property<T>(_ selector: AudioObjectPropertySelector, of object: AudioObjectID, _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr
        }
    }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("environment: \(message)\n".utf8))
    }

    private static func powerSourceType() -> String? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        return IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    }

    /// The current thread's scheduling priority when below that of default QoS although it asks for at least default.
    /// `taskpolicy` and launchd jobs other than `ProcessType` `Interactive` demote every thread of the process and its
    /// children; `getpriority` and `qos_class_main` each miss some (both miss `Adaptive`), the priority shows them all.
    private static func demotedPriority() -> Int32? {
        // BASEPRI_DEFAULT; XNU caps userInteractive and userInitiated to it in a process without an app role.
        let defaultPriority: Int32 = 31
        guard qos_class_self().rawValue >= QOS_CLASS_DEFAULT.rawValue, let priority = currentPriority(),
              priority < defaultPriority
        else { return nil }
        return priority
    }

    /// The base scheduling priority of a new thread with `qos`.
    private static func priority(of qos: QualityOfService) -> Int32? {
        // Written before `done.signal()`, read after `done.wait()`.
        final class Probe: @unchecked Sendable {
            var priority: Int32?
            let done = DispatchSemaphore(value: 0)
        }
        let probe = Probe()
        let thread = Thread {
            probe.priority = currentPriority()
            probe.done.signal()
        }
        thread.qualityOfService = qos
        thread.start()
        probe.done.wait()
        return probe.priority
    }

    /// The current thread's base scheduling priority.
    private static func currentPriority() -> Int32? {
        var info = thread_extended_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<integer_t>.size)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.pth_priority : nil
    }

    private static func name(of state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
