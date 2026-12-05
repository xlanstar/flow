import CoreAudio
import FlowDiagnostics
import FlowMedia
public import FlowModuleAPI
import os
import Synchronization

/// `AudioOutputFactory` for passthrough: plays IEC 61937 bursts on the default output device, taken exclusively through
/// the Core Audio HAL (docs/architecture/audio.md#passthrough). Decoded audio is left to `FlowAVAudio`.
struct ExclusiveOutputFactory<Hardware: AudioHardware>: AudioOutputFactory {
    let hardware: Hardware
    let claims: ExclusiveClaims

    var id: String { "coreaudio" }

    func supportsPassthrough(_ format: PCMFormat) -> Bool {
        format.passthrough != nil && hardware.takes(format)
    }

    func make(source: any AudioRenderSource, preferred: PCMFormat) throws -> any AudioOutput {
        guard preferred.passthrough != nil else { throw ExclusiveOutputError.decodedAudio }
        guard hardware.takes(preferred) else { throw ExclusiveOutputError.unsupported(preferred) }
        return ExclusiveOutput(source: source, format: preferred, hardware: hardware, claims: claims)
    }
}

/// Plays bursts through an IO proc on the default output device while started; holds the device only then.
///
/// `start` claims the device (hog mode, no mixing, a non-mixable physical format for the bursts; see `DeviceClaim`) and
/// starts the IO proc; `stop`, a failed `start`, and `deinit` stop it and put the device back. While started, a change
/// that ends the claim (another default device, the device gone or taken by another process, its format changed) is
/// reported with `outputFormatDidChange()`, so the core replaces this output or restarts it on the new device.
final class ExclusiveOutput<Hardware: AudioHardware>: AudioOutput, Sendable {
    /// The bursts; never changes.
    let format: PCMFormat
    private let source: any AudioRenderSource
    private let hardware: Hardware
    private let claims: ExclusiveClaims
    private let control = Mutex<Started?>(nil)

    private struct Started {
        let claim: DeviceClaim
        let proc: AudioDeviceIOProcID
        /// What `proc` renders through, unretained.
        let state: ExclusiveRenderState
        let observation: Hardware.Observation
    }

    init(source: any AudioRenderSource, format: PCMFormat, hardware: Hardware, claims: ExclusiveClaims) {
        self.source = source
        self.format = format
        self.hardware = hardware
        self.claims = claims
    }

    deinit {
        stop()
    }

    /// The device is chosen at each `start`, so there is nothing to adopt.
    func updateFormat() -> PCMFormat { format }

    func start() throws {
        try control.withLock { started throws(ExclusiveOutputError) in
            guard started == nil else { return }
            started = try begin()
        }
    }

    func stop() {
        control.withLock { started in
            guard let current = started.take() else { return }
            end(current)
        }
    }

    /// Nothing is buffered inside.
    func flush() {}

    /// Bursts play at 1; the core leaves passthrough for any other rate.
    func setRate(_: Double) {}

    // MARK: Device

    /// Under `control`. Claims the default output device and starts the IO proc; on failure leaves the device as it was.
    private func begin() throws(ExclusiveOutputError) -> Started {
        guard let (device, target) = hardware.burstTarget(for: format) else {
            // The device changed while stopped: the core replaces this output.
            source.outputFormatDidChange()
            throw .unsupported(format)
        }
        guard claims.reserve(device, stop: { [weak self] in self?.stop() }) else { throw .claimed(device) }
        let claim: DeviceClaim
        do {
            claim = try hardware.claim(device, for: target)
        } catch {
            claims.remove(device)
            if case .hogged = error { source.outputFormatDidChange() }
            throw error
        }
        let state = ExclusiveRenderState(
            source: source, format: format, streamIndex: target.streamIndex, latency: hardware.outputLatency(of: device, stream: target.stream)
        )
        let proc: AudioDeviceIOProcID
        do {
            proc = try hardware.startIO(on: device, exclusiveIOProc, clientData: Unmanaged.passUnretained(state).toOpaque())
        } catch {
            hardware.release(claim)
            claims.remove(device)
            throw .hal(error)
        }
        let observation = hardware.observe(device: device, stream: target.stream) { [weak self, hardware] in
            // Changes this output made itself leave the claim intact.
            guard let self, !hardware.holds(claim) else { return }
            source.outputFormatDidChange()
        }
        let (codec, rate, channels) = (format.passthrough?.rawValue ?? "", format.sampleRate, format.channelCount)
        log.publish(.default, "claimed device \(device) for \(codec) bursts, \(rate) Hz, \(channels) ch, as \(fourCharacterCode(target.format.mFormatID))")
        return Started(claim: claim, proc: proc, state: state, observation: observation)
    }

    /// Under `control`. Stops the IO proc, then puts the device back; the caller releases the render state afterwards.
    private func end(_ started: Started) {
        hardware.endObservation(started.observation)
        hardware.stopIO(started.proc, on: started.claim.device)
        hardware.release(started.claim)
        claims.remove(started.claim.device)
    }
}

let log = FlowLog.logger(module: "FlowCoreAudio")
