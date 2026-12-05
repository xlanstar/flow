import CoreAudio
import Darwin
import FlowDiagnostics
import FlowModuleAPI
import os
import Synchronization

/// What claiming a device for passthrough changed, so `release` puts back exactly that.
struct DeviceClaim: Sendable {
    let device: AudioObjectID
    let target: BurstStreamFormat
    /// The stream's format before the claim, if the claim changed it.
    fileprivate(set) var replacedFormat: AudioStreamBasicDescription?
    fileprivate(set) var disabledMixing = false
    fileprivate(set) var tookHogMode = false
}

enum ExclusiveOutputError: Error, Equatable, CustomStringConvertible {
    /// `make` got decoded audio, which `FlowAVAudio` plays.
    case decodedAudio
    /// No default output device, or none with a non-mixable format for the bursts.
    case unsupported(PCMFormat)
    /// Another process holds the device exclusively.
    case hogged(by: pid_t)
    /// Another exclusive output of this process holds the device.
    case claimed(AudioObjectID)
    case hal(HALError)

    var description: String {
        switch self {
        case .decodedAudio: "only passthrough bursts, not decoded audio"
        case .unsupported(let format): "the default output device has no non-mixable format for \(format)"
        case .hogged(let owner): "process \(owner) holds the output device exclusively"
        case .claimed(let device): "device \(device) is already claimed for passthrough"
        case .hal(let error): error.description
        }
    }
}

extension AudioHardware {
    /// The default output device and where it would play `bursts`; `nil` if it cannot.
    func burstTarget(for bursts: PCMFormat) -> (device: AudioObjectID, target: BurstStreamFormat)? {
        guard let device = defaultOutputDevice(), isAlive(device) else { return nil }
        let streams = outputStreams(of: device).map { ($0, availablePhysicalFormats(of: $0)) }
        return BurstStreamFormat.choose(for: bursts, among: streams).map { (device, $0) }
    }

    /// Whether the default output device plays `bursts` now: it has a format for them and no other process holds it.
    func takes(_ bursts: PCMFormat) -> Bool {
        guard let (device, _) = burstTarget(for: bursts) else { return false }
        let owner = hogMode(of: device)
        return owner == -1 || owner == processID
    }

    /// Takes `device` exclusively, stops it mixing, and sets `target`'s stream to its format (docs/architecture/audio.md#passthrough).
    /// On failure, puts back what it changed.
    func claim(_ device: AudioObjectID, for target: BurstStreamFormat) throws(ExclusiveOutputError) -> DeviceClaim {
        var claim = DeviceClaim(device: device, target: target)
        do throws(ExclusiveOutputError) {
            let owner = hogMode(of: device)
            guard owner == -1 || owner == processID else { throw .hogged(by: owner) }
            // Also taken over when this process holds it already: a claim whose release failed.
            if owner != processID {
                do { try setHogMode(processID, of: device) } catch { throw .hal(error) }
                let holder = hogMode(of: device)
                guard holder == processID else { throw .hogged(by: holder) }
            }
            claim.tookHogMode = true
            // Not fatal: a non-mixable format is not mixed either way.
            if mixing(of: device) == true {
                do {
                    try setMixing(false, of: device)
                    claim.disabledMixing = true
                } catch {
                    log.failure(.error, "disabling mixing on device \(device) failed", error)
                }
            }
            guard let current = physicalFormat(of: target.stream) else {
                throw .hal(HALError(operation: "reading the physical format", status: kAudioHardwareUnknownPropertyError))
            }
            if !current.isSameFormat(as: target.format) {
                do { try setPhysicalFormat(target.format, of: target.stream) } catch { throw .hal(error) }
                claim.replacedFormat = current
            }
            return claim
        } catch {
            release(claim)
            throw error
        }
    }

    /// Puts back what `claim` changed, in reverse order, trying every step; logs failures (e.g. the device is gone).
    @discardableResult
    func release(_ claim: DeviceClaim) -> [HALError] {
        var failures: [HALError] = []
        if let format = claim.replacedFormat {
            do { try setPhysicalFormat(format, of: claim.target.stream) } catch { failures.append(error) }
        }
        if claim.disabledMixing {
            do { try setMixing(true, of: claim.device) } catch { failures.append(error) }
        }
        if claim.tookHogMode, hogMode(of: claim.device) == processID {
            do { try setHogMode(-1, of: claim.device) } catch { failures.append(error) }
        }
        for failure in failures {
            log.failure(.error, "restoring device \(claim.device) failed", failure)
        }
        return failures
    }

    /// Whether `claim`'s device is still the default output, held by this process, and in the claimed format.
    func holds(_ claim: DeviceClaim) -> Bool {
        guard defaultOutputDevice() == claim.device, isAlive(claim.device), hogMode(of: claim.device) == processID,
              let format = physicalFormat(of: claim.target.stream)
        else { return false }
        return format.isSameFormat(as: claim.target.format)
    }
}

/// The devices this process's exclusive outputs hold: at most one output per device, and every claim released when the
/// module deactivates, the last step of quitting (docs/architecture/audio.md#passthrough).
final class ExclusiveClaims: Sendable {
    static let shared = ExclusiveClaims()

    /// What stops each holder's output, which releases its claim.
    private let holders = Mutex<[AudioObjectID: @Sendable () -> Void]>([:])

    /// Reserves `device` for an output that `stop` stops; `false` if another output holds it.
    func reserve(_ device: AudioObjectID, stop: @escaping @Sendable () -> Void) -> Bool {
        holders.withLock { holders in
            guard holders[device] == nil else { return false }
            holders[device] = stop
            return true
        }
    }

    func remove(_ device: AudioObjectID) {
        _ = holders.withLock { $0.removeValue(forKey: device) }
    }

    var devices: [AudioObjectID] { holders.withLock { Array($0.keys) } }

    /// Stops every output holding a device.
    func releaseAll() {
        for stop in holders.withLock({ Array($0.values) }) {
            stop()
        }
    }
}
