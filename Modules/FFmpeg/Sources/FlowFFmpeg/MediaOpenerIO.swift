import FlowModuleAPI
import Foundation
import libavformat
import libavutil
import Synchronization

/// `AVFormatContext.io_open` and `io_close2` through a `MediaOpener`: libavformat's hls demuxer opens variant playlists
/// and segments with them, each as a `MediaSourceIO`, so network I/O stays in the media sources
/// (docs/architecture/modules.md#ffmpeg).
///
/// libavformat calls back on the thread that drives the context; `cancel()` runs on any.
final class MediaOpenerIO {
    private let opener: any MediaOpener
    private let interrupt: FFmpegInterrupt
    /// A local playlist may name local files; a remote one only `http` and `https` URLs.
    private let opensFiles: Bool
    /// What libavformat holds open, by context.
    private var opened: [UnsafeMutablePointer<AVIOContext>: MediaSourceIO] = [:]
    /// Their sources by context address, for `cancel()` on another thread.
    private let sources = Mutex<[Int: any MediaSource]>([:])
    /// The last failure to open or read a URL; libavformat reports it with another code, or skips the segment.
    private(set) var failure: (any Error)?

    init(opener: any MediaOpener, interrupt: FFmpegInterrupt, opensFiles: Bool) {
        self.opener = opener
        self.interrupt = interrupt
        self.opensFiles = opensFiles
    }

    /// Opens URLs of `format` through `self`, which its `opaque` borrows: `self` must outlive the context.
    func install(on format: UnsafeMutablePointer<AVFormatContext>) {
        format.pointee.opaque = Unmanaged.passUnretained(self).toOpaque()
        format.pointee.io_open = Self.open
        format.pointee.io_close2 = Self.close
    }

    /// Any thread, after `interrupt` is set: interrupts an open connecting and the reads of the sources open.
    func cancel() {
        opener.cancel()
        for source in sources.withLock({ Array($0.values) }) { source.cancel() }
    }

    private func open(_ pb: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>, url text: String, flags: Int32, options: OpaquePointer?) -> Int32 {
        // libavformat drops a context it passes back in: closed here, or its source would stay open with the demuxer.
        if let replaced = pb.pointee, opened[replaced] != nil {
            _ = close(replaced)
            pb.pointee = nil
        }
        if interrupt.isSet { return LibAV.exit }
        // Other schemes include `crypto+https`, an encrypted segment (docs/codecs.md#containers).
        guard flags & AVIO_FLAG_WRITE == 0, let url = URL(string: text, encodingInvalidCharacters: true),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || opensFiles && scheme == "file"
        else {
            failure = FFmpegError.unsupported("cannot open \(text)")
            return -EPERM
        }
        let source: any MediaSource
        do {
            source = try opener.open(url)
        } catch is CancellationError {
            // The load was cancelled while the demuxer was made: stops like `cancel()`, without the hls demuxer's retries.
            interrupt.set()
            return LibAV.exit
        } catch {
            failure = error
            return -EIO
        }
        // An HLS byte range: libavformat passes it instead of seeking for http URLs.
        let io: MediaSourceIO
        do {
            io = try MediaSourceIO(
                source: source,
                interrupt: interrupt,
                start: Self.integer("offset", in: options) ?? 0,
                end: Self.integer("end_offset", in: options)
            ) { [unowned self] in failure = $0 }
        } catch {
            return -ENOMEM
        }
        guard let context = io.context else { return -ENOMEM }
        sources.withLock { $0[Int(bitPattern: context)] = source }
        // `cancel()` ran before the source was listed.
        if interrupt.isSet {
            _ = sources.withLock { $0.removeValue(forKey: Int(bitPattern: context)) }
            return LibAV.exit
        }
        opened[context] = io
        pb.pointee = context
        return 0
    }

    private func close(_ context: UnsafeMutablePointer<AVIOContext>) -> Int32 {
        _ = sources.withLock { $0.removeValue(forKey: Int(bitPattern: context)) }
        // Its `deinit` frees the context.
        return opened.removeValue(forKey: context) == nil ? -EINVAL : 0
    }

    private static func integer(_ key: String, in options: OpaquePointer?) -> Int64? {
        guard let entry = av_dict_get(options, key, nil, 0), let value = entry.pointee.value else { return nil }
        return Int64(String(cString: value))
    }

    private static let open: @convention(c) (
        UnsafeMutablePointer<AVFormatContext>?,
        UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
        UnsafePointer<CChar>?,
        Int32,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> Int32 = { format, pb, url, flags, options in
        guard let opaque = format?.pointee.opaque, let pb, let url else { return -EINVAL }
        let io = Unmanaged<MediaOpenerIO>.fromOpaque(opaque).takeUnretainedValue()
        return io.open(pb, url: String(cString: url), flags: flags, options: options?.pointee)
    }

    private static let close: @convention(c) (UnsafeMutablePointer<AVFormatContext>?, UnsafeMutablePointer<AVIOContext>?) -> Int32 = { format, context in
        guard let opaque = format?.pointee.opaque, let context else { return -EINVAL }
        return Unmanaged<MediaOpenerIO>.fromOpaque(opaque).takeUnretainedValue().close(context)
    }
}
