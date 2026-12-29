import FlowDiagnostics
import FlowMedia
import Foundation
import libavcodec
import libavutil
import os

/// Error from FFmpeg or the media source behind it.
enum FFmpegError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    /// A libav* call failed; `message` comes from `av_strerror`.
    case call(String, code: Int32, message: String)
    /// The `MediaSource` failed while FFmpeg was reading: its English description and, if it has one, its description in
    /// the app's language, passed on as this error's.
    case source(String, localized: String?)
    case unsupported(String)
    case outOfMemory
    /// `FFmpegDemuxer.cancel()` stopped it.
    case cancelled

    var description: String {
        switch self {
        case .call(let function, let code, let message): "\(function) failed (\(code)): \(message)"
        case .source(let message, _): "media source: \(message)"
        case .unsupported(let message): "unsupported: \(message)"
        case .outOfMemory: "out of memory"
        case .cancelled: "cancelled"
        }
    }

    /// The source's, for the user (docs/architecture/player-api.md#errors); FFmpeg's own errors only describe themselves in
    /// English.
    var errorDescription: String? {
        if case .source(_, let localized) = self { localized } else { nil }
    }

    /// A `MediaSource` failure, with its description in the app's language if it has one.
    static func source(_ error: any Error) -> FFmpegError {
        .source(String(describing: error), localized: (error as? any LocalizedError)?.errorDescription)
    }

    /// `code` from `function`, with the `av_strerror` text.
    static func call(_ function: String, _ code: Int32) -> FFmpegError {
        let message = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 128) { buffer -> String in
            guard let base = buffer.baseAddress, av_strerror(code, base, buffer.count) == 0 else { return "unknown error" }
            return String(cString: base)
        }
        return .call(function, code: code, message: message)
    }
}

/// FFmpeg constants that are function-like macros in C and therefore not imported.
enum LibAV {
    static let noPTS = Int64.min
    /// `AVERROR_EOF`: `-MKTAG('E', 'O', 'F', ' ')`.
    static let eof = -Int32(bitPattern: 0x45 | 0x4F << 8 | 0x46 << 16 | 0x20 << 24)
    static let again = -EAGAIN
    /// `AVERROR_EXIT`: `-MKTAG('E', 'X', 'I', 'T')`, returned once interrupted.
    static let exit = -Int32(bitPattern: 0x45 | 0x58 << 8 | 0x49 << 16 | 0x54 << 24)
    static let nanoseconds = AVRational(num: 1, den: 1_000_000_000)
    /// `AV_TIME_BASE_Q`, a macro in C.
    static let microseconds = AVRational(num: 1, den: AV_TIME_BASE)

    /// `value` in time base `base`, exact when possible; `nil` for `AV_NOPTS_VALUE`.
    @inline(__always)
    static func time(_ value: Int64, _ base: AVRational) -> MediaTime? {
        guard value != noPTS, base.num > 0, base.den > 0 else { return nil }
        if base.num == 1 { return MediaTime(value: value, timescale: base.den) }
        let (product, overflow) = value.multipliedReportingOverflow(by: Int64(base.num))
        if !overflow { return MediaTime(value: product, timescale: base.den) }
        return MediaTime(nanoseconds: av_rescale_q(value, base, nanoseconds))
    }

    /// `time` in time base `base`, rounded down.
    static func timestamp(_ time: MediaTime, _ base: AVRational) -> Int64 {
        av_rescale_q_rnd(time.value, AVRational(num: 1, den: time.timescale), base, AV_ROUND_DOWN)
    }

    /// Sample rate and channel layout of the first frame decoded from `bytes`, which hold whole frames: for streams
    /// whose container gives none (AAC in MPEG-TS), as `avformat_find_stream_info` would find them. The decoded rate,
    /// not the header's: implicitly signaled HE-AAC doubles it. Control plane: opens a decoder.
    static func audioParameters(_ codec: CodecID, _ bytes: UnsafeRawBufferPointer) -> (sampleRate: Int, layout: ChannelLayout)? {
        guard let decoder = avcodec_find_decoder(codec.avCodecID), let base = bytes.baseAddress else { return nil }
        var context = avcodec_alloc_context3(decoder)
        var packet = av_packet_alloc()
        var frame = av_frame_alloc()
        defer {
            avcodec_free_context(&context)
            av_packet_free(&packet)
            av_frame_free(&frame)
        }
        guard let context, let packet, let frame, avcodec_open2(context, decoder, nil) >= 0,
              av_new_packet(packet, Int32(bytes.count)) >= 0 else { return nil }
        packet.pointee.data.update(from: base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        guard avcodec_send_packet(context, packet) >= 0 else { return nil }
        // Drains decoders that hold a frame back.
        _ = avcodec_send_packet(context, nil)
        guard avcodec_receive_frame(context, frame) >= 0 else { return nil }
        let layout = ChannelLayout(frame.pointee.ch_layout)
        guard frame.pointee.sample_rate > 0, layout.channelCount > 0 else { return nil }
        return (Int(frame.pointee.sample_rate), layout)
    }

    // Cold: keeps the error path out of the per-packet loop.
    /// A corrupt packet costs its output, not the track (as in ffmpeg without `-xerror`); only running out of memory is fatal.
    @inline(never)
    static func skipUnlessFatal(_ code: Int32, _ function: String) throws(FFmpegError) {
        guard code != -ENOMEM else { throw .call(function, code) }
        ffmpegLog.publish(.default, "\(function): \(FFmpegError.call(function, code).description); skipping")
    }

    /// Routes FFmpeg's log to `os.Logger` once per process; FFmpeg would otherwise print to stderr.
    static let installLog: Void = {
        av_log_set_level(AV_LOG_WARNING)
        av_log_set_callback { context, level, format, arguments in
            guard level <= av_log_get_level(), let format, let arguments else { return }
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: 512) { line in
                guard let base = line.baseAddress else { return }
                var prefix: Int32 = 1
                av_log_format_line2(context, level, format, arguments, base, Int32(line.count), &prefix)
                let message = String(cString: base).trimmingSuffix(while: \.isNewline)
                if level <= AV_LOG_ERROR {
                    ffmpegLog.publish(.error, message)
                } else {
                    ffmpegLog.publish(.default, message)
                }
            }
        }
    }()
}

let ffmpegLog = FlowLog.logger(module: "FlowFFmpeg")

extension String {
    fileprivate func trimmingSuffix(while predicate: (Character) -> Bool) -> String {
        var result = self
        while let last = result.last, predicate(last) { result.removeLast() }
        return result
    }
}

/// `Packet.owner` for packets from `FFmpegDemuxer`: holds a reference to the packet's data buffer.
// @unchecked: the reference is only released, in `deinit`; AVBufferRef counts atomically, so any thread may release it.
final class FFmpegBuffer: @unchecked Sendable {
    /// Backs the packet's `bytes`; valid while `self` is alive. Callers may `av_buffer_ref` it, never unref it.
    let buffer: UnsafeMutablePointer<AVBufferRef>

    init(_ buffer: UnsafeMutablePointer<AVBufferRef>) {
        self.buffer = buffer
    }

    deinit {
        var buffer: UnsafeMutablePointer<AVBufferRef>? = buffer
        av_buffer_unref(&buffer)
    }
}
