// Only with the `Metrics` trait, so the app does not ship them (docs/benchmark.md#infrastructure).
#if Metrics
public import AudioToolbox
public import AVFAudio
public import FlowModuleAPI
import Synchronization

// Audio render work of internal types for Micro benchmarks, reached through contract types only, so the types stay
// internal (docs/architecture/packages.md#boundary-rules).

/// A render state for `source`, bound to a slot as `AVAudioEngineOutput` binds one, rendered as its source
/// node's block renders it, without an engine.
@_spi(Benchmark) public final class DetachedAudioRender {
    private let state: AudioRenderState

    /// `nil` if every slot is taken or `AUNewTimePitch` is unavailable.
    public init?(source: any AudioRenderSource, format: PCMFormat) {
        guard let slot = AudioRenderSlots.acquire() else { return nil }
        guard let state = try? AudioRenderState(source: source, format: format, slot: slot) else {
            AudioRenderSlots.release(slot)
            return nil
        }
        AudioRenderSlots.bind(state)
        state.enabled.store(true, ordering: .sequentiallyConsistent)
        self.state = state
    }

    deinit {
        state.disable()
        AudioRenderSlots.release(state.slot)
    }

    /// As `AudioOutput.setRate`.
    public func setRate(_ rate: Double) {
        state.parameters.rate.store(rate.bitPattern, ordering: .relaxed)
    }

    /// What the slot's render block does.
    public func render(
        silence: UnsafeMutablePointer<ObjCBool>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AVAudioFrameCount,
        output: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        AudioRenderSlots.render(state.slot, silence, timestamp, frameCount, output)
    }
}
#endif
