import FlowMedia
import FlowModuleAPI
import libavcodec
import libavformat
import libavutil

/// Packs AC-3, E-AC-3, DTS, and TrueHD packets into IEC 61937 bursts with libavformat's spdif muxer, for passthrough
/// (PLAY-16). The bursts reach the sink as exact Float32 samples (`PCMFormat.passthrough`), one per 16-bit word.
///
/// Every method after `init` runs on the Audio decode thread. The muxer writes through a custom `AVIOContext` (FFmpeg is
/// built without protocols); the output buffer is reused, and steady-state packing allocates only inside FFmpeg.
final class FFmpegPassthroughPacker: AudioDecoder {
    /// AVIO's write granularity; a multiple of every burst format's frame size.
    static let bufferSize = 64 * 1024

    private let format: AudioFormat
    private let output: PCMFormat
    private let sink: any PCMSink
    private let scratch: ScratchPacket
    private var muxer: UnsafeMutablePointer<AVFormatContext>?
    private var io: UnsafeMutablePointer<AVIOContext>?
    /// One burst sample per 16-bit word of an AVIO write.
    private let samples: UnsafeMutablePointer<Float>
    /// Bytes of a frame split across AVIO writes; never expected, but a lost byte would swap every word after it.
    private let carry: UnsafeMutableRawBufferPointer
    private var carried = 0
    /// Media time of the next sample written; set from the first packet after `flush`.
    private var pendingPTS: MediaTime?
    private var needsPTS = true

    /// The bursts' format: IEC 61937 carries AC-3 and DTS at the source rate in two channels, E-AC-3 at four times the
    /// rate, and TrueHD in eight channels at 192 kHz (HDMI high bit rate). DTS keeps only its core, so its rate must be a
    /// core rate. `nil` for other codecs and rates.
    static func burstFormat(for format: AudioFormat) -> PCMFormat? {
        let rate = format.sampleRate
        let baseRates = [32_000, 44_100, 48_000]
        switch format.codec {
        case .ac3 where baseRates.contains(rate), .dts where baseRates.contains(rate):
            return PCMFormat(sampleRate: rate, channelCount: 2, passthrough: format.codec)
        case .eac3 where baseRates.contains(rate):
            return PCMFormat(sampleRate: rate * 4, channelCount: 2, passthrough: .eac3)
        case .truehd where [48_000, 96_000, 192_000].contains(rate):
            return PCMFormat(sampleRate: 192_000, channelCount: 8, passthrough: .truehd)
        default:
            return nil
        }
    }

    /// Control plane.
    init(format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws(FFmpegError) {
        guard let burst = Self.burstFormat(for: format), burst == output else {
            throw .unsupported("no IEC 61937 bursts of \(format.codec) in \(output)")
        }
        self.format = format
        self.output = output
        self.sink = sink
        scratch = try ScratchPacket()
        // Allocated after the steps that throw before every property is set: deinit, which frees them, is then skipped.
        carry = .allocate(byteCount: output.channelCount * 2, alignment: 2)
        samples = .allocate(capacity: Self.bufferSize / 2)
        try openMuxer()
    }

    deinit {
        closeMuxer()
        carry.deallocate()
        samples.deallocate()
    }

    func decode(_ packet: Packet) throws {
        // A burst holds whole frames, so the decoder delay a discard covers cannot be cut out.
        guard !packet.isDiscardable else { return }
        if muxer == nil { try openMuxer() }
        guard let muxer, let io else { return }
        if needsPTS {
            pendingPTS = packet.pts
            needsPTS = false
        }
        try scratch.send(packet, referenced: false) { scratch in
            // The muxer takes no timestamps; ones from before a seek would read as going back.
            scratch.pointee.pts = LibAV.noPTS
            scratch.pointee.dts = LibAV.noPTS
            let code = av_write_frame(muxer, scratch)
            guard code >= 0 else {
                try LibAV.skipUnlessFatal(code, "av_write_frame")
                return
            }
            avio_flush(io)
        }
    }

    /// Bursts are written as their packets arrive; a partial E-AC-3 or TrueHD burst at the end is dropped.
    func drain() throws {}

    /// Drops a partial burst by reopening the muxer on the next packet.
    func flush() {
        closeMuxer()
        carried = 0
        pendingPTS = nil
        needsPTS = true
    }

    // MARK: Muxer

    private func openMuxer() throws(FFmpegError) {
        guard let buffer = av_malloc(Self.bufferSize) else { throw .outOfMemory }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        // The context only borrows `self`, which frees it in `closeMuxer`.
        guard let io = avio_alloc_context(
            buffer.assumingMemoryBound(to: UInt8.self), Int32(Self.bufferSize), 1, opaque, nil, Self.write, nil
        ) else {
            av_free(buffer)
            throw .outOfMemory
        }
        self.io = io
        var context: UnsafeMutablePointer<AVFormatContext>?
        var code = avformat_alloc_output_context2(&context, av_guess_format("spdif", nil, nil), nil, nil)
        guard code >= 0, let context else { throw .call("avformat_alloc_output_context2", code) }
        muxer = context
        context.pointee.pb = io
        guard let stream = avformat_new_stream(context, nil), let parameters = stream.pointee.codecpar else { throw .outOfMemory }
        parameters.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        parameters.pointee.codec_id = format.codec.avCodecID
        parameters.pointee.sample_rate = Int32(format.sampleRate)
        av_channel_layout_default(&parameters.pointee.ch_layout, Int32(max(format.channelCount, 1)))
        code = avformat_write_header(context, nil)
        guard code >= 0 else { throw .call("avformat_write_header", code) }
    }

    private func closeMuxer() {
        avformat_free_context(muxer)
        muxer = nil
        // FFmpeg may have replaced the buffer it was given; free the current one.
        if let io { av_freep(&io.pointee.buffer) }
        avio_context_free(&io)
    }

    // MARK: Output

    /// Little-endian 16-bit words, as the muxer writes them without the `be` flag. Internal for tests.
    func write(_ bytes: UnsafeRawBufferPointer) -> Int32 {
        var input = bytes
        let frameBytes = carry.count
        if carried > 0 {
            let count = min(frameBytes - carried, input.count)
            UnsafeMutableRawBufferPointer(rebasing: carry[carried..<(carried + count)])
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: input[..<count]))
            carried += count
            input = UnsafeRawBufferPointer(rebasing: input[count...])
            guard carried == frameBytes else { return Int32(bytes.count) }
            emit(UnsafeRawBufferPointer(carry))
            carried = 0
        }
        let whole = input.count - input.count % frameBytes
        if whole > 0 { emit(UnsafeRawBufferPointer(rebasing: input[..<whole])) }
        let rest = input.count - whole
        if rest > 0 {
            UnsafeMutableRawBufferPointer(rebasing: carry[..<rest]).copyMemory(from: UnsafeRawBufferPointer(rebasing: input[whole...]))
            carried = rest
        }
        return Int32(bytes.count)
    }

    /// Whole frames of words to the sink.
    private func emit(_ bytes: UnsafeRawBufferPointer) {
        var offset = 0
        while offset < bytes.count {
            // A multiple of the frame size.
            let count = min(bytes.count - offset, Self.bufferSize) / 2
            for index in 0..<count {
                let word = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + index * 2, as: Int16.self))
                samples[index] = Float(word) / 32_768
            }
            sink.write(UnsafeBufferPointer(start: samples, count: count), pts: pendingPTS)
            pendingPTS = nil
            offset += count * 2
        }
    }

    private static let write: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
        guard let opaque, let buffer, size > 0 else { return size }
        let packer = Unmanaged<FFmpegPassthroughPacker>.fromOpaque(opaque).takeUnretainedValue()
        return packer.write(UnsafeRawBufferPointer(start: buffer, count: Int(size)))
    }
}
