import FlowComponents
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import os

/// An audio output with the PCM ring of its format and the decoder, or passthrough packer, that fills it
/// (docs/architecture/audio.md#passthrough). Made off the main actor at load and when the output is replaced.
struct AudioChain {
    let output: any AudioOutput
    /// `ActiveComponents.audioOutput`, and the outputs that failed to open.
    let outputs: ComponentSelector
    let pcm: PCMBuffer
    /// `EngineConfiguration.audioHighWater` in frames of `pcm`.
    let highWaterFrames: Int
    let sink: AudioPCMSink
    let decoder: any AudioDecoder
    /// `ActiveComponents.audioDecoder`: the decoder's or the packer's.
    let decoderID: String?
    /// The PCM decoders tried; a packer is chosen apart, so it leaves them as they were.
    let decoders: ComponentSelector
    /// Why passing through failed, if it was tried and the chain decodes instead.
    var passthroughFailure: String?

    /// Passes `format` through when `passthrough` allows it and a decoder factory packs it into bursts an output takes;
    /// otherwise, or if that fails, decodes it to PCM for the first output that opens.
    /// - Parameters:
    ///   - decoders: The PCM decoders tried before; those that failed stay skipped.
    ///   - loudness: The media's; continued across chains.
    /// - Throws: `allCandidatesFailed` if no output opens or no decoder takes `format`.
    // swiftlint:disable:next function_parameter_count - The parts of a chain, all needed to make one.
    static func make(
        _ format: AudioFormat,
        passthrough: Bool,
        outputs: [any AudioOutputFactory],
        decoders: ComponentSelector,
        factories: [any AudioDecoderFactory],
        source: AudioSourceProxy,
        loudness: LoudnessHistory,
        shared: PlaybackAtomics,
        configuration: EngineConfiguration,
        producerWakeup: Wakeup
    ) throws(EngineError) -> AudioChain {
        let ring = { (format: PCMFormat) in
            let (pcm, highWaterFrames) = MediaPipelineBuilder.pcmBuffer(format, configuration: configuration, producerWakeup: producerWakeup)
            return (pcm, highWaterFrames, AudioPCMSink(pcm: pcm, shared: shared, loudness: loudness))
        }
        var passthroughFailure: String?
        if passthrough, let plan = PassthroughPlan(format, factories: factories, outputs: outputs) {
            do {
                var outputSelector = ComponentSelector(.audioOutput)
                let output = try outputSelector.select(plan.outputs, id: \.id) { factory in
                    let output = try factory.make(source: source, preferred: plan.bursts)
                    guard output.format == plan.bursts else { throw PassthroughMismatch(format: output.format) }
                    return output
                }
                let (pcm, highWaterFrames, sink) = ring(plan.bursts)
                var packers = ComponentSelector(.audioDecoder)
                let packer = try packers.select(plan.packers, id: \.id) { try $0.make(format, output: plan.bursts, sink: sink) }
                let (codec, rate, channels) = (format.codec.rawValue, plan.bursts.sampleRate, plan.bursts.channelCount)
                FlowLog.audio.publish(.default, "passthrough: \(codec) as \(rate) Hz, \(channels) ch")
                return AudioChain(
                    output: output,
                    outputs: outputSelector,
                    pcm: pcm,
                    highWaterFrames: highWaterFrames,
                    sink: sink,
                    decoder: packer,
                    decoderID: packers.chosen,
                    decoders: decoders
                )
            } catch {
                let reason = String(describing: error)
                FlowLog.audio.publish(.default, "passthrough unavailable, decoding: \(reason)")
                passthroughFailure = reason
            }
        }

        let candidates = ComponentSelector.audioDecoders(factories, for: format)
        // No output for a track no decoder takes.
        if candidates.factories.isEmpty { throw .allCandidatesFailed(kind: .audioDecoder, reasons: candidates.declined) }
        var outputSelector = ComponentSelector(.audioOutput)
        let preferred = PCMFormat(sampleRate: max(format.sampleRate, 1), channelCount: max(format.channelCount, 1))
        let output = try outputSelector.select(Candidates(outputs), id: \.id) { try $0.make(source: source, preferred: preferred) }
        let (pcm, highWaterFrames, sink) = ring(output.format)
        var decoders = decoders
        let decoder = try decoders.select(candidates, id: \.id) { try $0.make(format, output: output.format, sink: sink) }
        return AudioChain(
            output: output,
            outputs: outputSelector,
            pcm: pcm,
            highWaterFrames: highWaterFrames,
            sink: sink,
            decoder: decoder,
            decoderID: decoders.chosen,
            decoders: decoders,
            passthroughFailure: passthroughFailure
        )
    }
}

/// How a track would pass through: the burst format the first packing decoder factory reports, the factories that pack
/// into it, and the outputs whose device takes it. `nil` if any is missing.
struct PassthroughPlan {
    let bursts: PCMFormat
    let packers: Candidates<any AudioDecoderFactory>
    let outputs: Candidates<any AudioOutputFactory>

    init?(_ format: AudioFormat, factories: [any AudioDecoderFactory], outputs: [any AudioOutputFactory]) {
        guard let bursts = factories.lazy.compactMap({ $0.passthroughFormat(for: format) }).first else { return nil }
        let takers = outputs.filter { $0.supportsPassthrough(bursts) }
        guard !takers.isEmpty else { return nil }
        self.bursts = bursts
        packers = Candidates(factories.filter { $0.passthroughFormat(for: format) == bursts })
        self.outputs = Candidates(takers)
    }
}

/// A passthrough output adopted another format than the bursts.
private struct PassthroughMismatch: Error, CustomStringConvertible {
    let format: PCMFormat
    var description: String { "the output adopted \(format) instead of the bursts" }
}
