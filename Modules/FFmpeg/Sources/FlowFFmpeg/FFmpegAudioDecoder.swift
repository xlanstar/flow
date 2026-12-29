public import FlowMedia
public import FlowModuleAPI
import libavcodec
import libavutil
import libswresample
import os

/// libavcodec audio decoding, resampled by libswresample to the output's interleaved Float32.
/// Codecs are the decoders `scripts/build-ffmpeg.sh` enables (docs/codecs.md#audio). For a passthrough output, packs
/// AC-3, E-AC-3, DTS, and TrueHD into IEC 61937 bursts instead (`FFmpegPassthroughPacker`).
@_spi(Benchmark) public struct FFmpegAudioDecoderFactory: AudioDecoderFactory {
    public var id: String { "ffmpeg-audio" }

    public init() {}

    public func support(for format: AudioFormat) -> DecoderSupport {
        FFmpegAudioDecoder.decoder(for: format.codec) != nil ? .software : .none(reason: "no \(format.codec) decoder")
    }

    public func make(_ format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws -> any AudioDecoder {
        LibAV.installLog
        if output.passthrough != nil { return try FFmpegPassthroughPacker(format: format, output: output, sink: sink) }
        return try FFmpegAudioDecoder(format: format, output: output, sink: sink)
    }

    public func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        FFmpegPassthroughPacker.burstFormat(for: format)
    }
}

/// Every method after `init` runs on the Audio decode thread. Frames, packets, and the output buffer are reused;
/// steady-state decoding allocates only inside FFmpeg.
final class FFmpegAudioDecoder: AudioDecoder {
    private let output: PCMFormat
    private let sink: any PCMSink
    private let context: CodecContext
    private let scratch: ScratchPacket
    private let frame: UnsafeMutablePointer<AVFrame>
    // Unchecked below: only the Audio decode thread touches them after `init`, and a dynamic check would cost every
    // frame.
    @exclusivity(unchecked) private var resampler: OpaquePointer?
    @exclusivity(unchecked) private var outputLayout = AVChannelLayout()
    /// Input the resampler is configured for.
    @exclusivity(unchecked) private var inputLayout = AVChannelLayout()
    @exclusivity(unchecked) private var inputFormat: Int32 = -1
    @exclusivity(unchecked) private var inputRate: Int32 = 0
    /// Interleaved output frames; grows only if a frame exceeds it.
    @exclusivity(unchecked) private var buffer: UnsafeMutablePointer<Float>
    @exclusivity(unchecked) private var capacity: Int
    private let planes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>

    static func decoder(for codec: CodecID) -> UnsafePointer<AVCodec>? {
        CodecContext.decoder(for: codec, type: AVMEDIA_TYPE_AUDIO)
    }

    /// Control plane.
    init(format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws(FFmpegError) {
        self.output = output
        self.sink = sink
        guard let decoder = Self.decoder(for: format.codec) else { throw .unsupported("no decoder for \(format.codec)") }
        // Frame timestamps come out in nanoseconds after trims.
        context = try CodecContext(decoder, extradata: format.extradata) { codec in
            codec.pointee.sample_rate = Int32(format.sampleRate)
            // Codecs without a layout of their own (PCM) take the container's; the resampler mixes down from it.
            av_channel_layout_uninit(&codec.pointee.ch_layout)
            format.channelLayout.write(to: &codec.pointee.ch_layout)
            codec.pointee.block_align = Int32(format.blockAlign ?? 0)
            codec.pointee.thread_count = 1
        }
        scratch = try ScratchPacket()
        guard let frame = av_frame_alloc() else { throw .outOfMemory }
        self.frame = frame
        // Allocated after the steps that throw before every property is set: deinit, which frees them, is then skipped.
        capacity = 8192
        buffer = .allocate(capacity: capacity * output.channelCount)
        planes = .allocate(capacity: 1)
        planes.initialize(to: UnsafeMutableRawPointer(buffer).assumingMemoryBound(to: UInt8.self))
        av_channel_layout_default(&outputLayout, Int32(output.channelCount))
    }

    deinit {
        var frame: UnsafeMutablePointer<AVFrame>? = frame
        av_frame_free(&frame)
        swr_free(&resampler)
        av_channel_layout_uninit(&outputLayout)
        av_channel_layout_uninit(&inputLayout)
        buffer.deallocate()
        planes.deallocate()
    }

    func decode(_ packet: Packet) throws {
        let codec = context.pointer
        try scratch.send(packet, referenced: true) { scratch in
            var code = avcodec_send_packet(codec, scratch)
            if code == LibAV.again {
                try receiveFrames()
                code = avcodec_send_packet(codec, scratch)
            }
            guard code >= 0 else {
                try LibAV.skipUnlessFatal(code, "avcodec_send_packet")
                return
            }
            try receiveFrames()
        }
    }

    func drain() throws {
        let codec = context.pointer
        let code = avcodec_send_packet(codec, nil)
        guard code >= 0 || code == LibAV.eof else { throw FFmpegError.call("avcodec_send_packet", code) }
        try receiveFrames()
        // Resampler tail.
        guard let resampler, swr_is_initialized(resampler) != 0 else { return }
        while true {
            let count = swr_convert(resampler, planes, Int32(capacity), nil, 0)
            guard count > 0 else { break }
            sink.write(UnsafeBufferPointer(start: buffer, count: Int(count) * output.channelCount), pts: nil)
        }
    }

    func flush() {
        context.flush()
        if let resampler, swr_is_initialized(resampler) != 0 {
            // Drops samples buffered for interpolation; the options stay.
            swr_close(resampler)
            swr_init(resampler)
        }
    }

    // MARK: Output

    private func receiveFrames() throws {
        let codec = context.pointer
        while true {
            let code = avcodec_receive_frame(codec, frame)
            if code == LibAV.again || code == LibAV.eof { return }
            guard code >= 0 else {
                try LibAV.skipUnlessFatal(code, "avcodec_receive_frame")
                continue
            }
            defer { av_frame_unref(frame) }
            try write(frame)
        }
    }

    private func write(_ frame: UnsafeMutablePointer<AVFrame>) throws {
        let frames = Int(frame.pointee.nb_samples)
        guard frames > 0 else { return }
        let timestamp = frame.pointee.best_effort_timestamp
        let channels = output.channelCount

        // Already interleaved Float32 in the output layout and rate: no conversion.
        if frame.pointee.format == AV_SAMPLE_FMT_FLT.rawValue, frame.pointee.sample_rate == Int32(output.sampleRate),
           av_channel_layout_compare(&frame.pointee.ch_layout, &outputLayout) == 0,
           let data = frame.pointee.extended_data?[0] {
            let samples = UnsafeRawPointer(data).assumingMemoryBound(to: Float.self)
            sink.write(UnsafeBufferPointer(start: samples, count: frames * channels), pts: Self.time(timestamp))
            return
        }

        let resampler = try configureResampler(for: frame)
        let needed = Int(swr_get_out_samples(resampler, Int32(frames)))
        if needed > capacity { grow(to: needed) }
        // Input still inside the resampler shifts the first output sample earlier.
        let delay = swr_get_delay(resampler, 1_000_000_000)
        guard let input = frame.pointee.extended_data else { return }
        let count = input.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: Int(frame.pointee.ch_layout.nb_channels)) {
            swr_convert(resampler, planes, Int32(capacity), $0, Int32(frames))
        }
        guard count >= 0 else { throw FFmpegError.call("swr_convert", count) }
        guard count > 0 else { return }
        let pts = timestamp != LibAV.noPTS ? Self.time(timestamp - delay) : nil
        sink.write(UnsafeBufferPointer(start: buffer, count: Int(count) * channels), pts: pts)
    }

    /// The resampler for `frame`'s format; rebuilt only when the input format changes (first frame, mid-stream switch).
    private func configureResampler(for frame: UnsafeMutablePointer<AVFrame>) throws(FFmpegError) -> OpaquePointer {
        if let resampler, frame.pointee.format == inputFormat, frame.pointee.sample_rate == inputRate,
           av_channel_layout_compare(&frame.pointee.ch_layout, &inputLayout) == 0 {
            return resampler
        }
        swr_free(&resampler)
        var code = swr_alloc_set_opts2(
            &resampler,
            &outputLayout, AV_SAMPLE_FMT_FLT, Int32(output.sampleRate),
            &frame.pointee.ch_layout, AVSampleFormat(rawValue: frame.pointee.format), frame.pointee.sample_rate,
            0, nil
        )
        guard code >= 0, let resampler else { throw .call("swr_alloc_set_opts2", code) }
        code = swr_init(resampler)
        guard code >= 0 else { throw .call("swr_init", code) }
        av_channel_layout_uninit(&inputLayout)
        av_channel_layout_copy(&inputLayout, &frame.pointee.ch_layout)
        inputFormat = frame.pointee.format
        inputRate = frame.pointee.sample_rate
        return resampler
    }

    private func grow(to frames: Int) {
        buffer.deallocate()
        capacity = frames
        buffer = .allocate(capacity: frames * output.channelCount)
        planes.pointee = UnsafeMutableRawPointer(buffer).assumingMemoryBound(to: UInt8.self)
    }

    private static func time(_ nanoseconds: Int64) -> MediaTime? {
        nanoseconds == LibAV.noPTS ? nil : MediaTime(nanoseconds: nanoseconds)
    }
}
