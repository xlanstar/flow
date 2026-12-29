public import FlowMedia

/// How a decoder factory handles a format; `.hardware` is preferred over `.software` (docs/architecture/engine.md#decoding).
public enum DecoderSupport: Sendable, Equatable {
    /// `reason`: a short English phrase for logs and `PlayerError.detail`, e.g. `"12-bit is not supported"`.
    case none(reason: String)
    case software
    case hardware
}

// MARK: Video

/// Negotiates the frame layout like FFmpeg's `get_format` (docs/architecture/engine.md#decoding): `accepting` is what
/// the display samples (`DisplayRuntime.acceptedPixelFormats`), and the decoder outputs one of them.
public protocol VideoDecoderFactory: Sendable {
    var id: String { get }
    /// `.none` also when none of the layouts the decoder can output for `format` is in `accepting`, e.g.
    /// `"no accepted layout for 10-bit 4:2:2"`.
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport
    /// Control plane. Frames go to `sink`; the queue behind it belongs to the core. The decoder's `outputFormat` is its
    /// preferred layout in `accepting` (its native one where accepted). Throw to fall back to the next factory.
    /// - Parameter heldFrames: Most pushed frames the core holds at once (queue, display, exact seek); a decoder with a
    ///   bounded buffer pool needs them plus its own references (docs/architecture/engine.md#frame-budget).
    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
    /// Like `make`, for frames nobody waits on in real time (thumbnails, docs/architecture/engine.md#thumbnails): decode at a
    /// lower priority than playback where the decoder can. Defaults to `make`.
    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder
}

extension VideoDecoderFactory {
    public func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try make(format, accepting: accepting, heldFrames: heldFrames, sink: sink)
    }
}

/// Bounds of the video decoder contract, which the core sizes its frame queue for (docs/architecture/engine.md#frame-budget).
public enum VideoDecoderLimits {
    /// Largest `VideoDecoder.outputDelay`: H.264 / HEVC reordering (16) plus 8 for frame threads. The core rejects a
    /// decoder that delays more.
    public static let maxOutputDelay = 24
}

/// Every method runs on the Video decode thread.
///
/// Output contract: IOSurface-backed buffers in `outputFormat`, `ColorInfo` filled in, no color conversion,
/// increasing PTS order (reorder inside the decoder), `VideoFrame.generation` copied from the packet, and no frame for
/// a `Packet.isDiscardable` packet.
public protocol VideoDecoder: AnyObject {
    /// Pixel layout of every frame; stable after `make`, so the Display Graph can compile before the first frame.
    var outputFormat: VideoPixelFormat { get }
    /// `false` if the decoder converts its native layout to `outputFormat` (docs/architecture/engine.md#decoding); stable
    /// after `make`. Reported in `PlayerStatistics.video`.
    var outputIsNative: Bool { get }
    /// Packets an asynchronous decoder accepted and has not returned a frame, drop, or error for; the core counts them
    /// toward its queue high water. Excludes frames the decoder already has back (e.g. waiting for reordering).
    /// 0 after `drain` and `flush`. Must be cheap (an atomic load).
    var framesInFlight: Int { get }
    /// Most frames the decoder keeps after a call returns besides `framesInFlight` (reordering, frame threads), all of
    /// which one later `decode` or `drain` may push at once; stable after `make`, at most
    /// `VideoDecoderLimits.maxOutputDelay`. The core's queue has room for them (docs/architecture/engine.md#frame-budget).
    var outputDelay: Int { get }
    /// Whether the decoder bounds its buffer pool by `make`'s `heldFrames`; stable after `make`. `false` for one whose
    /// pool grows as needed (VideoToolbox), which the core then keeps when it holds more frames
    /// (docs/architecture/engine.md#frame-budget). Defaults to `true`.
    var usesHeldFrames: Bool { get }
    /// May return before the frame is out (asynchronous decoders push from their callback).
    /// Throw only when decoding cannot go on (skip corrupt packets instead); the core then switches to the next factory,
    /// or keeps this decoder for `VideoDecoderError.resetRequired`.
    func decode(_ packet: Packet) throws
    /// At end of stream: emit every pending frame (e.g. reordered B-frames) before returning. Throws like `decode`.
    func drain() throws
    /// Drops pending frames and internal state; keeps resources. No frames may be pushed after it returns.
    func flush()
}

/// Errors after which a video decoder can go on, unlike any other error from `decode` or `drain`.
public enum VideoDecoderError: Error, Sendable, Equatable {
    /// The decoder recovered (e.g. rebuilt its session after sleep or a GPU change) but lost its reference frames. The
    /// core keeps it, flushes it, and decodes again from the keyframe before the current position (docs/architecture/engine.md#decoding).
    case resetRequired
}

extension VideoDecoder {
    /// Synchronous decoders push every frame before `decode` returns.
    public var framesInFlight: Int { 0 }

    public var usesHeldFrames: Bool { true }
}

/// Implemented by the core; never blocks. Backpressure comes from the core pausing `decode` calls.
/// Holds no decoder, so a decoder may keep its sink.
public protocol FrameSink: AnyObject, Sendable {
    /// Video decode thread or the decoder's callback, one at a time, in increasing PTS order.
    func push(_ frame: VideoFrame)
    /// Decoder's callback, after `VideoDecoder.framesInFlight` dropped without a `push` in the same callback (a dropped,
    /// failed, or held frame), so the core can resume decoding. Extra calls are harmless.
    func framesInFlightDidDecrease()
}

// MARK: Audio

public protocol AudioDecoderFactory: Sendable {
    var id: String { get }
    func support(for format: AudioFormat) -> DecoderSupport
    /// Control plane. Decoded audio must be resampled to `output` and written to `sink`. With `output.passthrough` set
    /// (a format from `passthroughFormat(for:)`), the decoder writes the packets as IEC 61937 bursts in it instead.
    func make(_ format: AudioFormat, output: PCMFormat, sink: any PCMSink) throws -> any AudioDecoder
    /// Control plane. The format of `format`'s IEC 61937 bursts if `make` packs them for passthrough (PLAY-16); `nil` if
    /// not. Default `nil`.
    func passthroughFormat(for format: AudioFormat) -> PCMFormat?
}

extension AudioDecoderFactory {
    public func passthroughFormat(for format: AudioFormat) -> PCMFormat? { nil }
}

/// Every method runs on the Audio decode thread. Applies `Packet.trim` and `Packet.isDiscardable` to the output; a
/// passthrough packer drops discardable packets but cannot trim within a burst.
public protocol AudioDecoder: AnyObject {
    /// Writes the resulting PCM to the sink before returning.
    /// Throw only when decoding cannot go on (skip corrupt packets instead); the core then switches to the next factory.
    func decode(_ packet: Packet) throws
    /// At end of stream: writes buffered samples (decoder delay, resampler tail).
    func drain() throws
    /// Drops buffered samples and state; keeps resources.
    func flush()
}

/// Implemented by the core; the PCM ring between the Audio decode and Audio render threads.
/// Holds no decoder, so a decoder may keep its sink.
public protocol PCMSink: AnyObject {
    /// Audio decode thread, only from inside `AudioDecoder.decode` or `drain`.
    /// - Parameters:
    ///   - samples: Interleaved frames in the output `PCMFormat`.
    ///   - pts: Media time of the first frame; `nil` continues right after the previous write.
    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?)
}
