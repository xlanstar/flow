import FlowModuleAPI
import Foundation
import libavformat
import libavutil
import Synchronization

/// Set by `FFmpegDemuxer.cancel()` from any thread; `MediaSourceIO` and libavformat (`AVIOInterruptCB`) poll it.
final class FFmpegInterrupt: Sendable {
    private let flag = Atomic<Bool>(false)

    var isSet: Bool { flag.load(ordering: .relaxed) }

    func set() {
        flag.store(true, ordering: .relaxed)
    }

    /// For `AVFormatContext.interrupt_callback`; borrows `self`, so `self` must outlive the context.
    var callback: AVIOInterruptCB {
        AVIOInterruptCB(callback: Self.poll, opaque: Unmanaged.passUnretained(self).toOpaque())
    }

    private static let poll: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { opaque in
        guard let opaque else { return 0 }
        return Unmanaged<FFmpegInterrupt>.fromOpaque(opaque).takeUnretainedValue().isSet ? 1 : 0
    }
}

/// Custom `AVIOContext` reading through a `MediaSource`; FFmpeg is built without protocols.
///
/// FFmpeg calls back on the thread that drives the format context (control plane while opening, then the Demux thread).
final class MediaSourceIO {
    /// libavformat's read granularity; reused for the context's lifetime.
    static let bufferSize = 64 * 1024

    let source: any MediaSource
    private let interrupt: FFmpegInterrupt
    private(set) var context: UnsafeMutablePointer<AVIOContext>?
    private var position: Int64
    /// Reads end here, e.g. at the end of an HLS byte range.
    private let end: Int64?
    /// Last source failure, surfaced in the error that FFmpeg reports as `EIO`.
    private(set) var sourceError: (any Error)?
    /// Told of each source failure, e.g. by `MediaOpenerIO` for the demuxer's error.
    private let onFailure: ((any Error) -> Void)?

    /// Reads from `start` up to `end`, in the source's offsets.
    init(
        source: any MediaSource,
        interrupt: FFmpegInterrupt,
        start: Int64 = 0,
        end: Int64? = nil,
        onFailure: ((any Error) -> Void)? = nil
    ) throws(FFmpegError) {
        self.source = source
        self.interrupt = interrupt
        position = start
        self.end = end
        self.onFailure = onFailure
        guard let buffer = av_malloc(Self.bufferSize) else { throw .outOfMemory }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        // The context only borrows `self`: the owner frees the context in `deinit` before `self` goes away.
        guard let context = avio_alloc_context(
            buffer.assumingMemoryBound(to: UInt8.self), Int32(Self.bufferSize), 0, opaque, Self.read, nil, Self.seek
        ) else {
            av_free(buffer)
            throw .outOfMemory
        }
        context.pointee.seekable = source.isSeekable ? AVIO_SEEKABLE_NORMAL : 0
        // Positions are the source's offsets, as in `seek`: libavformat's seek to an HLS byte range's start is then none.
        context.pointee.pos = start
        self.context = context
    }

    deinit {
        // FFmpeg may have replaced the buffer it was given; free the current one.
        if let context { av_freep(&context.pointee.buffer) }
        avio_context_free(&context)
    }

    /// Error to report for a failed FFmpeg call: `.cancelled` once interrupted, the source failure if FFmpeg only saw
    /// `EIO`, else `otherSource`'s failure (one the demuxer opened, which libavformat reports otherwise).
    func error(_ function: String, _ code: Int32, otherSource: (any Error)? = nil) -> FFmpegError {
        if code == LibAV.exit || interrupt.isSet { return .cancelled }
        if code == -EIO, let sourceError { return .source(sourceError) }
        if let otherSource { return .source(otherSource) }
        return .call(function, code)
    }

    private func read(into buffer: UnsafeMutableRawBufferPointer) -> Int32 {
        if interrupt.isSet { return LibAV.exit }
        var buffer = buffer
        if let end {
            guard position < end else { return LibAV.eof }
            buffer = UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(Int(clamping: end - position)))
        }
        do {
            let count = try source.read(into: buffer, at: position)
            guard count > 0 else { return LibAV.eof }
            position += Int64(count)
            return Int32(count)
        } catch {
            sourceError = error
            onFailure?(error)
            return -EIO
        }
    }

    private func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence & AVSEEK_SIZE != 0 { return source.length ?? Int64(-ENOSYS) }
        let target: Int64
        switch whence & ~AVSEEK_FORCE {
        case SEEK_SET: target = offset
        case SEEK_CUR: target = position + offset
        case SEEK_END:
            guard let length = source.length else { return Int64(-ENOSYS) }
            target = length + offset
        default: return Int64(-EINVAL)
        }
        guard target >= 0 else { return Int64(-EINVAL) }
        position = target
        return target
    }

    private static let read: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
        guard let opaque, let buffer, size > 0 else { return -EINVAL }
        let io = Unmanaged<MediaSourceIO>.fromOpaque(opaque).takeUnretainedValue()
        return io.read(into: UnsafeMutableRawBufferPointer(start: buffer, count: Int(size)))
    }

    private static let seek: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64 = { opaque, offset, whence in
        guard let opaque else { return Int64(-EINVAL) }
        return Unmanaged<MediaSourceIO>.fromOpaque(opaque).takeUnretainedValue().seek(offset: offset, whence: whence)
    }
}
