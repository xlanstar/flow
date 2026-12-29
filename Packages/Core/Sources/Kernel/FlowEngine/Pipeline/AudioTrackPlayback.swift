import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import Foundation
import os

/// The audio track of one media: its `AudioDecodeWorker` and Audio decode thread, the decoders tried for it, the output
/// and its format (docs/architecture/audio.md#audio-graph), passthrough (docs/architecture/audio.md#passthrough), and the
/// switch to the next decoder (docs/architecture/engine.md#decoding). Owned by `MediaPipeline` on the control plane.
final class AudioTrackPlayback: PipelineStage {
    let track: Track
    let format: AudioFormat
    /// `ActiveComponents.audioOutput`.
    var outputID: String? { outputs.chosen }
    /// `ActiveComponents.audioDecoder`, the decoder's or the passthrough packer's; `nil` once no decoder takes the
    /// track, and audio stays ended.
    private(set) var decoderID: String?
    private let worker: AudioDecodeWorker
    /// The PCM decoders tried, the current one chosen unless passing through.
    private var decoders: ComponentSelector
    /// The outputs tried for the current one.
    private var outputs: ComponentSelector
    private var control: AudioOutputControl
    private let source: AudioSourceProxy
    private let shared: PlaybackAtomics
    private let sync: SyncController
    private let configuration: EngineConfiguration
    private var thread: DataThread?
    /// What `setRunning` and `setRate` asked for last, for an output that replaces the current one.
    private var wantsRunning = false
    private var rate = 1.0
    /// Why the passthrough packer failed; the track is decoded from then on.
    private var passthroughFailure: String?

    /// - Parameters:
    ///   - chain: The output and decoder chosen at load.
    ///   - source: `chain.output`'s source; holds the renderer of the current PCM ring.
    init(
        track: Track,
        format: AudioFormat,
        worker: AudioDecodeWorker,
        chain: AudioChain,
        source: AudioSourceProxy,
        shared: PlaybackAtomics,
        sync: SyncController,
        configuration: EngineConfiguration
    ) {
        self.track = track
        self.format = format
        outputs = chain.outputs
        decoderID = chain.decoderID
        self.worker = worker
        decoders = chain.decoders
        control = AudioOutputControl(output: chain.output)
        self.source = source
        self.shared = shared
        self.sync = sync
        self.configuration = configuration
    }

    /// The codec passed through to the output; `nil` while decoding.
    var passthrough: CodecID? { control.output.format.passthrough }

    /// The track's packets, which the Demux thread fills.
    var packets: PacketQueue { worker.packets }

    /// Wakes the Audio decode thread to notice a seek.
    func wake() {
        worker.wakeup.signal()
    }

    /// Starts or stops the output on `Flow.AudioControl`; returns at once.
    func setRunning(_ running: Bool) {
        wantsRunning = running
        control.setRunning(running)
    }

    /// Drops what the output has queued (seek).
    func flush() {
        control.output.flush()
    }

    func setRate(_ rate: Double) {
        self.rate = rate
        control.output.setRate(rate)
    }

    // MARK: PipelineStage

    var threadID: UInt64? { thread?.threadID }

    func start() {
        assert(thread == nil, "The previous Audio decode thread was not joined")
        thread = DataThread(name: "Flow.AudioDecode", qualityOfService: .userInteractive) { [worker] in worker.run() }
        thread?.start()
    }

    func requestStop() {
        wake()
    }

    /// Also stops the output, with no job left, before it is released.
    nonisolated(nonsending) func join() async {
        control.setRunning(false)
        await control.settle()
        await thread?.join()
    }

    private nonisolated(nonsending) func haltThread() async {
        worker.halt()
        await thread?.join()
        thread = nil
    }

    // MARK: Decoder fallback, format change, and passthrough

    /// docs/architecture/engine.md#decoding: like `VideoTrackPlayback.replaceDecoder`. A failed passthrough packer is not
    /// replaced: the track is decoded from then on, by an output for PCM. If it throws, the Audio decode thread runs on
    /// without a decoder: audio stays ended and its packets are drained. Run in `PipelineCommandQueue`.
    /// - Parameter reason: Why the current decoder failed; `nil` if it did not, and another is preferred while decoding.
    nonisolated(nonsending) func replaceDecoder(
        _ factories: [any AudioDecoderFactory],
        outputs: [any AudioOutputFactory],
        reason: String?
    ) async throws(EngineError) -> Bool {
        if passthrough != nil, let reason {
            passthroughFailure = reason
            return try await replaceOutput(passthrough: false, outputs: outputs, factories: factories)
        }
        await haltThread()
        var decoder: (any AudioDecoder)?
        defer {
            if !shared.isStopping {
                // The failed decoder, if replaced, is released here on the control plane.
                worker.resume(with: decoder)
                start()
            }
        }
        guard !shared.isStopping else { return false }
        var selector = decoders
        if let reason { selector.fail(reason) }
        let choice: DecoderChoice<any AudioDecoder>
        do {
            choice = try await Self.makeDecoder(factories, selector: selector, format: format, sink: worker.sink)
        } catch {
            decoderID = nil
            throw error
        }
        guard !shared.isStopping else { return false }
        decoder = choice.decoder
        decoders = choice.selector
        decoderID = choice.selector.chosen
        return true
    }

    /// docs/architecture/audio.md#passthrough: passes the track through while `allowed` and an output takes its bursts,
    /// decodes it otherwise, and replaces the output when that changes. After `AudioRenderSource.outputFormatDidChange()`
    /// (`formatChanged`) an output kept adopts its new format (`updateFormat`). Returns `true` if the PCM ring changed; the
    /// caller then decodes again from the position, since the old ring's samples are dropped. Run in
    /// `PipelineCommandQueue`, so it compares with the last output and format adopted.
    /// - Throws: `allCandidatesFailed` if no output opens or no decoder takes the track; audio then stays ended.
    nonisolated(nonsending) func renewOutput(
        passthrough allowed: Bool,
        formatChanged: Bool,
        outputs: [any AudioOutputFactory],
        factories: [any AudioDecoderFactory]
    ) async throws(EngineError) -> Bool {
        guard decoderID != nil else { return false }
        let wanted = allowed && passthroughFailure == nil
        let target = wanted ? await Self.passthroughTarget(format, factories: factories, outputs: outputs) : nil
        let current = control.output.format
        let keeps = if current.passthrough != nil {
            target?.bursts == current && target?.outputIDs.contains { $0 == outputID } == true
        } else {
            target == nil
        }
        if !keeps { return try await replaceOutput(passthrough: wanted, outputs: outputs, factories: factories) }
        return formatChanged ? try await updateFormat(factories) : false
    }

    /// docs/architecture/modules.md#enabling-and-disabling: replaces the output, with its ring and decoder, if a load now would choose
    /// another output from `outputs` or pass through otherwise; else only the decoder, if a load would choose another
    /// from `factories`. Skips what failed for the track. Returns `true` if the PCM ring or decoder changed; the caller
    /// then decodes again from the position. Audio that stays ended is left so. Run in `PipelineCommandQueue`.
    /// - Throws: Like `renewOutput`; audio then stays ended.
    nonisolated(nonsending) func reselect(
        passthrough allowed: Bool,
        outputs: [any AudioOutputFactory],
        factories: [any AudioDecoderFactory]
    ) async throws(EngineError) -> Bool {
        guard decoderID != nil else { return false }
        let wanted = allowed && passthroughFailure == nil
        let preferred = await Self.preferredChain(
            format, passthrough: wanted, outputs: outputs, factories: factories, tried: self.outputs, decoders: decoders
        )
        let otherOutput = preferred.passthrough != (passthrough != nil) || preferred.outputID != outputID
        // A packer comes with its output's chain.
        if otherOutput || preferred.passthrough && preferred.decoderID != decoderID {
            return try await replaceOutput(passthrough: wanted, outputs: outputs, factories: factories)
        }
        guard preferred.decoderID != decoderID else { return false }
        return try await replaceDecoder(factories, outputs: outputs, reason: nil)
    }

    /// What `AudioChain.make` would try first.
    private struct PreferredChain: Sendable {
        var passthrough: Bool
        var outputID: String?
        /// The decoder's, or the packer's.
        var decoderID: String?
    }

    /// The output and decoder, or packer, `AudioChain.make` would try first, queried `offPool` (devices).
    // swiftlint:disable:next function_parameter_count - Off the main actor, so it takes what the choice needs, not `self`.
    private static func preferredChain(
        _ format: AudioFormat,
        passthrough: Bool,
        outputs: [any AudioOutputFactory],
        factories: [any AudioDecoderFactory],
        tried: ComponentSelector,
        decoders: ComponentSelector
    ) async -> PreferredChain {
        await offPool {
            if passthrough, let plan = PassthroughPlan(format, factories: factories, outputs: outputs) {
                return PreferredChain(passthrough: true, outputID: plan.outputs.factories.first?.id, decoderID: plan.packers.factories.first?.id)
            }
            let candidates = ComponentSelector.audioDecoders(factories, for: format).factories.map(\.id)
            return PreferredChain(passthrough: false, outputID: tried.preferred(outputs.map(\.id)), decoderID: decoders.preferred(candidates))
        }
    }

    /// The bursts `format` would pass through as and the outputs that take them, queried `offPool` (devices).
    private static func passthroughTarget(
        _ format: AudioFormat,
        factories: [any AudioDecoderFactory],
        outputs: [any AudioOutputFactory]
    ) async -> (bursts: PCMFormat, outputIDs: [String])? {
        await offPool { PassthroughPlan(format, factories: factories, outputs: outputs).map { ($0.bursts, $0.outputs.factories.map(\.id)) } }
    }

    /// Replaces the output, its PCM ring, and its decoder with a chain made for `passthrough` (`AudioChain.make`). The old
    /// output stays stopped until released. If it throws, audio stays ended.
    private nonisolated(nonsending) func replaceOutput(
        passthrough: Bool,
        outputs: [any AudioOutputFactory],
        factories: [any AudioDecoderFactory]
    ) async throws(EngineError) -> Bool {
        let (_, stopped) = await control.suspend { _ in }
        await haltThread()
        var chain: AudioChain?
        defer {
            if !shared.isStopping {
                // The old decoder and ring are released here on the control plane.
                if let chain {
                    worker.replace(sink: chain.sink, decoder: chain.decoder, highWaterFrames: chain.highWaterFrames)
                } else {
                    worker.dropDecoder()
                }
                worker.resume(with: nil)
                start()
            }
        }
        guard !shared.isStopping else { return false }
        do {
            chain = try await Self.makeChain(
                format,
                passthrough: passthrough,
                outputs: outputs,
                decoders: decoders,
                factories: factories,
                source: source,
                loudness: worker.sink.loudness,
                shared: shared,
                configuration: configuration,
                producerWakeup: worker.wakeup
            )
        } catch {
            decoderID = nil
            throw error
        }
        guard !shared.isStopping, let chain else { return false }
        let format = chain.output.format
        FlowLog.audio.publish(.default, "audio output replaced: \(format.sampleRate) Hz, \(format.channelCount) ch")
        source.install(AudioRenderer(pcm: chain.pcm, shared: shared, sync: sync), channelCount: format.channelCount, stopped)
        control = AudioOutputControl(output: chain.output)
        chain.output.setRate(rate)
        control.setRunning(wantsRunning)
        self.outputs = chain.outputs
        decoderID = chain.decoderID
        decoders = chain.decoders
        if let failure = chain.passthroughFailure { passthroughFailure = failure }
        return true
    }

    /// `AudioChain.make`, `offPool`.
    // swiftlint:disable:next function_parameter_count - Forwards `AudioChain.make`.
    private static func makeChain(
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
    ) async throws(EngineError) -> sending AudioChain {
        try await offPool { () throws(EngineError) in
            try AudioChain.make(
                format,
                passthrough: passthrough,
                outputs: outputs,
                decoders: decoders,
                factories: factories,
                source: source,
                loudness: loudness,
                shared: shared,
                configuration: configuration,
                producerWakeup: producerWakeup
            )
        }
    }

    /// docs/architecture/audio.md#audio-graph: adopts the output's new format with a PCM ring and an audio decoder for it, made
    /// off the main actor. Returns `true` if the format changed.
    /// - Throws: `allCandidatesFailed` if no decoder takes the new format; audio then stays ended.
    private nonisolated(nonsending) func updateFormat(_ factories: [any AudioDecoderFactory]) async throws(EngineError) -> Bool {
        // Held stopped, also through a `play()` meanwhile, until the source reads a ring in the new format.
        let (format, stopped) = await control.suspend { $0.updateFormat() }
        guard format != worker.sink.pcm.format else {
            control.resume()
            return false
        }
        FlowLog.audio.publish(.default, "audio output format: \(format.sampleRate) Hz, \(format.channelCount) ch")
        let (pcm, highWaterFrames) = MediaPipelineBuilder.pcmBuffer(format, configuration: configuration, producerWakeup: worker.wakeup)
        let sink = AudioPCMSink(pcm: pcm, shared: shared, loudness: worker.sink.loudness)
        // The next `start` runs on the queue after `resume`, so the render thread sees both.
        let renderer = AudioRenderer(pcm: pcm, shared: shared, sync: sync)
        source.install(renderer, channelCount: format.channelCount, stopped)
        control.resume()

        await haltThread()
        var decoder: (any AudioDecoder)?
        defer {
            if !shared.isStopping {
                // The old decoder, if replaced, and the old ring are released here on the control plane.
                worker.replace(sink: sink, decoder: decoder, highWaterFrames: highWaterFrames)
                worker.resume(with: nil)
                start()
            }
        }
        guard !shared.isStopping else { return false }
        let choice: DecoderChoice<any AudioDecoder>
        do {
            // The current decoder first; those that failed before stay skipped.
            choice = try await Self.makeDecoder(factories, selector: decoders, format: self.format, sink: sink)
        } catch {
            decoderID = nil
            throw error
        }
        guard !shared.isStopping else { return false }
        decoder = choice.decoder
        decoders = choice.selector
        decoderID = choice.selector.chosen
        return true
    }

    /// The first of `factories` that has not failed in `selector` and decodes `format` into `sink`'s PCM format; `offPool`.
    private static func makeDecoder(
        _ factories: [any AudioDecoderFactory],
        selector: ComponentSelector,
        format: AudioFormat,
        sink: AudioPCMSink
    ) async throws(EngineError) -> sending DecoderChoice<any AudioDecoder> {
        try await offPool { () throws(EngineError) in
            var selector = selector
            let decoder = try selector.select(ComponentSelector.audioDecoders(factories, for: format), id: \.id) {
                try $0.make(format, output: sink.pcm.format, sink: sink)
            }
            return DecoderChoice(decoder: decoder, selector: selector)
        }
    }
}
