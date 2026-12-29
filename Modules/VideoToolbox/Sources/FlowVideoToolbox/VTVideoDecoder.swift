import CoreMedia
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Synchronization
import VideoToolbox

/// Hardware H.264 / HEVC / VP9 / AV1 decoding, and ProRes (docs/architecture/engine.md#decoding).
struct VTVideoDecoderFactory: VideoDecoderFactory {
    var id: String { "videotoolbox" }

    /// `.hardware` for 4:2:0 or monochrome H.264 (Baseline / Main / High, 8-bit) and HEVC (Main / Main 10 / Main Still
    /// Picture, and format range extensions in 4:0:0, 4:2:2, or 4:4:4 at 8 or 10 bits), VP9 (profiles 0 and 2, 4:2:0 at
    /// 8 or 10 bits), and AV1 (Main: 4:2:0 or 4:0:0 at 8 or 10 bits) when the machine has the decoder; ProRes 422 and 4444
    /// also without a ProRes engine, as
    /// `.software`. `.none` with the reason otherwise, or when `accepting` lacks the layout, so the engine tries the next
    /// factory. Listed for users in docs/codecs.md#video.
    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        do {
            _ = try Self.outputFormat(for: format, accepting: accepting)
            return Self.decodesInHardware(format.codec) ? .hardware : .software
        } catch {
            return .none(reason: error.description)
        }
    }

    /// VideoToolbox sizes its own buffer pool, so `heldFrames` goes unused.
    func make(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try VTVideoDecoder(format: format, outputFormat: Self.outputFormat(for: format, accepting: accepting), sink: sink)
    }

    /// Without realtime priority, so playback's sessions go first.
    func makeBackground(_ format: VideoFormat, accepting: Set<VideoPixelFormat>, heldFrames: Int, sink: any FrameSink) throws -> any VideoDecoder {
        try VTVideoDecoder(format: format, outputFormat: Self.outputFormat(for: format, accepting: accepting), sink: sink, realTime: false)
    }

    /// `outputFormat(for:)` if `accepting` has it. No second choice: any other layout costs VideoToolbox a conversion
    /// (docs/architecture/engine.md#decoding).
    static func outputFormat(for format: VideoFormat, accepting: Set<VideoPixelFormat>) throws(Unsupported) -> VideoPixelFormat {
        let layout = try outputFormat(for: format)
        guard accepting.contains(layout) else {
            let chroma = format.chromaFormat.map { " \($0)" } ?? ""
            throw Unsupported("no accepted layout for \(format.bitDepth)-bit\(chroma)")
        }
        return layout
    }

    /// The layout VideoToolbox is asked for: the uncompressed form of its native output, except where the Display Graph
    /// lacks it (docs/architecture/engine.md#decoding). Whether this chip decodes a format range extension in hardware
    /// shows only when the session is made, so `make` fails then and the engine falls back.
    static func outputFormat(for format: VideoFormat) throws(Unsupported) -> VideoPixelFormat {
        try checkProfile(format)
        guard !format.size.isEmpty else { throw Unsupported("unknown picture size") }
        // ProRes needs none: each frame header carries its parameters.
        guard !format.extradata.isEmpty || format.codec == .prores else { throw Unsupported("no configuration record") }
        // RGB comes out as 4:4:4 planes holding G, B, R, which the identity matrix reads as such.
        guard let chroma = format.isRGB ? .yuv444 : format.chromaFormat else { throw Unsupported("unknown chroma format") }
        if !format.isRGB, chroma != .monochrome, format.chromaBitDepth != format.bitDepth {
            throw Unsupported("chroma bit depth \(format.chromaBitDepth.map(String.init) ?? "unknown") differs from luma \(format.bitDepth)")
        }
        let depths = switch format.codec {
        case .hevc, .vp9, .av1: [8, 10]
        // 4444 is 12-bit; both come out in 16 bits.
        case .prores: [10, 12]
        default: [8]
        }
        guard depths.contains(format.bitDepth) else { throw Unsupported("\(format.bitDepth)-bit is not supported") }
        return try layout(format.codec, chroma, highDepth: format.bitDepth > 8)
    }

    /// Codecs, profiles, and ProRes families VideoToolbox decodes, and whether this machine has the decoder.
    private static func checkProfile(_ format: VideoFormat) throws(Unsupported) {
        let profile = format.profile
        switch format.codec {
        case .h264:
            if let profile, ![66, 77, 100].contains(profile) { throw Unsupported("H.264 profile \(profile) is not supported") }
            guard hardwareH264 else { throw Unsupported("no hardware H.264 decoder") }
        case .hevc:
            // Main Still Picture is Main with one picture; 4 is format range extensions.
            if let profile, !(1...4).contains(profile) { throw Unsupported("HEVC profile \(profile) is not supported") }
            guard hardwareHEVC else { throw Unsupported("no hardware HEVC decoder") }
        case .vp9:
            // Profiles 1 and 3 are 4:2:2, 4:4:0, or 4:4:4.
            if let profile, ![0, 2].contains(profile) { throw Unsupported("VP9 profile \(profile) is not supported") }
            guard hardwareVP9 else { throw Unsupported("no hardware VP9 decoder") }
        case .av1:
            // High (4:4:4) and Professional (4:2:2, 12-bit) fail to make a session (M4 Max).
            if let profile, profile != 0 { throw Unsupported("AV1 profile \(profile) is not supported") }
            guard hardwareAV1 else { throw Unsupported("no hardware AV1 decoder") }
        case .prores:
            // ProRes RAW and unknown fourccs.
            guard proResCodecType(format) != nil else { throw Unsupported("ProRes \(fourcc(format.codecTag)) is not supported") }
        default:
            throw Unsupported("\(format.codec) is not supported")
        }
    }

    /// The source's own layout at 8 or 10 bits, ProRes's in 16; monochrome as luma only.
    private static func layout(_ codec: CodecID, _ chroma: ChromaFormat, highDepth: Bool) throws(Unsupported) -> VideoPixelFormat {
        if chroma == .monochrome, codec != .prores { return highDepth ? .gray10 : .gray }
        switch (codec, ChromaSubsampling(chroma)) {
        case (.h264, .yuv420), (.hevc, .yuv420), (.vp9, .yuv420), (.av1, .yuv420): return highDepth ? .p010 : .nv12
        case (.prores, .yuv422): return .p216
        case (.prores, .yuv444): return .p416
        case (.hevc, .yuv422): return highDepth ? .p210 : .nv16
        case (.hevc, .yuv444): return highDepth ? .p410 : .nv24
        default: throw Unsupported("\(codec) \(chroma) is not supported")
        }
    }

    /// ProRes 422 Proxy / LT / 422 / HQ and 4444 / 4444 XQ: the container's fourcc is the codec type.
    static func proResCodecType(_ format: VideoFormat) -> CMVideoCodecType? {
        // `codecTag` holds the first character in the low byte; `CMVideoCodecType` in the high one.
        guard let type = format.codecTag?.byteSwapped else { return nil }
        let proRes = [
            kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes422LT, kCMVideoCodecType_AppleProRes422,
            kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ,
        ]
        return proRes.contains(type) ? type : nil
    }

    /// Without a ProRes engine, VideoToolbox decodes ProRes in software.
    static func decodesInHardware(_ codec: CodecID) -> Bool {
        codec != .prores || hardwareProRes
    }

    private static func fourcc(_ tag: UInt32?) -> String {
        guard let tag else { return "without a fourcc" }
        return String(decoding: (0..<4).map { UInt8(truncatingIfNeeded: tag >> (8 * $0)) }, as: UTF8.self)
    }

    private static let hardwareH264 = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
    private static let hardwareHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    private static let hardwareProRes = VTIsHardwareDecodeSupported(kCMVideoCodecType_AppleProRes422)
    /// From the M3 on.
    static let hardwareAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    /// VP9 is a supplemental decoder: reported only once registered in this process (about 10 ms on an M4 Max).
    static let hardwareVP9 = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
    }()

    /// Any thread; blocks. The first session in a process loads VideoToolbox's decoder service (about 60 ms on an M4 Max,
    /// 1 ms afterwards); call early so the first `make` does not pay it. Returns whether a session was created.
    @discardableResult
    static func warmUp() -> Bool {
        _ = (hardwareH264, hardwareHEVC, hardwareVP9, hardwareAV1)
        var description: CMVideoFormatDescription?
        let atoms = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["avcC": warmUpConfiguration]] as CFDictionary
        guard CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_H264, width: 64, height: 64, extensions: atoms, formatDescriptionOut: &description
        ) == noErr, let description else { return false }
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: nil, imageBufferAttributes: nil,
            outputCallback: nil, decompressionSessionOut: &session
        )
        if let session { VTDecompressionSessionInvalidate(session) }
        return status == noErr && session != nil
    }

    /// `avcC` of a 64×64 H.264 Baseline stream.
    static let warmUpConfiguration = Data([
        0x01, 0x42, 0xC0, 0x0A, 0xFF, 0xE1, 0x00, 0x17, 0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x04, 0x26, 0xC0, 0x44, 0x00, 0x00, 0x03,
        0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0x08, 0x3C, 0x48, 0x99, 0x20, 0x01, 0x00, 0x05, 0x68, 0xCB, 0x83, 0xCB, 0x20,
    ])
}

/// Why `VTVideoDecoderFactory.support` returns `.none`; `make` throws it for such a format.
struct Unsupported: Error, Equatable, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}

struct VTError: Error, Sendable, Equatable, CustomStringConvertible {
    let function: String
    let status: OSStatus

    var description: String { "\(function) failed: OSStatus \(status)" }
}

/// Every method runs on the Video decode thread; frames arrive through `FrameReorder` on VideoToolbox's callback thread.
final class VTVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputIsNative: Bool
    /// `FrameReorder` holds at most the reorder depth of decoded frames.
    let outputDelay: Int
    private let description: CMVideoFormatDescription
    private let imageAttributes: CFDictionary
    private let reorder: FrameReorder
    /// `nil` for codecs whose frames come in decode order, one per packet: intra-only ProRes, VP9, whose hidden frames
    /// travel in a superframe with a shown one, and AV1, whose temporal unit holds one shown frame.
    private let pictureParser: PictureParser?
    /// Each frame header gives the fields.
    private let isProRes: Bool
    private let realTime: Bool
    private let requiresHardware: Bool
    /// Each frame of a codec without `pictureOrder` is its own epoch.
    private var frameEpoch = 0
    private var session: VTDecompressionSession?
    /// Identifies a submission to `reorder`; wraps within `FrameReorder.sequenceMask`.
    private var sequence: UInt32 = 0

    private static let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._EnableTemporalProcessing]

    /// Control plane. `outputFormat` from `VTVideoDecoderFactory.outputFormat(for:accepting:)`. `realTime` is
    /// VideoToolbox's priority hint: playback paces decoding, thumbnails do not.
    init(format: VideoFormat, outputFormat: VideoPixelFormat, sink: any FrameSink, realTime: Bool = true) throws {
        self.outputFormat = outputFormat
        let (codecType, atom): (CMVideoCodecType, String?) = switch format.codec {
        case .h264: (kCMVideoCodecType_H264, "avcC")
        case .hevc: (kCMVideoCodecType_HEVC, "hvcC")
        case .vp9: (kCMVideoCodecType_VP9, "vpcC")
        case .av1: (kCMVideoCodecType_AV1, "av1C")
        // Checked by `outputFormat`.
        default: (VTVideoDecoderFactory.proResCodecType(format) ?? 0, nil)
        }
        outputIsNative = Self.outputIsNative(format)
        requiresHardware = VTVideoDecoderFactory.decodesInHardware(format.codec)
        description = try Self.formatDescription(format, codecType: codecType, atom: atom)
        // Zero-copy: IOSurface-backed and Metal-compatible. Native layout except 10-bit 4:2:0 to 4:4:4, which VideoToolbox
        // converts (docs/architecture/engine.md#decoding).
        imageAttributes = [
            kCVPixelBufferPixelFormatTypeKey: outputFormat.cvPixelFormat(range: format.color.range),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary
        let defaultDuration = format.frameRate?.frameDuration ?? MediaTime(value: 1, timescale: 30)
        pictureParser = [.prores, .vp9, .av1].contains(format.codec) ? nil : try PictureParser(format)
        isProRes = format.codec == .prores
        outputDelay = Self.reorderDepth(format)
        reorder = FrameReorder(
            sink: sink, color: format.color, geometry: format.geometry, defaultDuration: defaultDuration, reorderDepth: outputDelay
        )
        self.realTime = realTime
        session = try makeSession()
    }

    var framesInFlight: Int { max(reorder.inFlight.load(ordering: .acquiring), 0) }

    /// VideoToolbox sizes its own pool (docs/architecture/engine.md#frame-budget).
    var usesHeldFrames: Bool { false }

    /// The DPB's upper bound, also taken when the format has no reorder depth.
    static let maxReorderDepth = 16

    /// Frames `FrameReorder` holds back: none for intra-only ProRes and for VP9 and AV1, which output one frame per
    /// packet in decode order; else the demuxer's reorder depth.
    static func reorderDepth(_ format: VideoFormat) -> Int {
        guard ![.prores, .vp9, .av1].contains(format.codec) else { return 0 }
        return min(format.reorderDepth ?? maxReorderDepth, maxReorderDepth)
    }

    /// Measured on an M4 Max (docs/architecture/engine.md#decoding): monochrome is natively `L008` / `L010`, ProRes the
    /// 16-bit `sv22` / `sv44`; 10-bit otherwise the packed `p420` / `p422` / `p444`, which VideoToolbox converts. ProRes
    /// 4444 with alpha is natively `y416`, which the format does not tell, so 4444 counts as converted.
    static func outputIsNative(_ format: VideoFormat) -> Bool {
        guard format.codec != .prores else { return format.chromaFormat != .yuv444 }
        return format.bitDepth == 8 || format.chromaFormat == .monochrome
    }

    deinit {
        guard let session else { return }
        reorder.discarding.store(true, ordering: .releasing)
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        // No callbacks after invalidation, so the unretained `reorder` reference in the callback record stays valid.
        VTDecompressionSessionInvalidate(session)
    }

    func decode(_ packet: Packet) throws {
        try checkFailure()
        guard !packet.bytes.isEmpty else { return }
        // Before anything can fail: the parser derives each POC from the previous packets'. `FrameReorder` orders by it
        // and repairs PTS (docs/architecture/engine.md#decoding).
        let (order, fields) = pictureParser?.picture(of: packet.bytes)
            ?? (nextFrameOrder(), isProRes ? ProResFrameHeader.fields(of: packet.bytes) : .progressive)
        let sample = try packet.sampleBuffer(pts: packet.pts ?? packet.dts, description: description)
        sequence = (sequence &+ 1) & FrameReorder.sequenceMask
        if !reorder.announce(sequence: sequence, order: order, fields: fields, pts: packet.pts, dts: packet.dts) {
            // Every slot is in flight: let VideoToolbox catch up, which drains the ring.
            if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
            _ = reorder.announce(sequence: sequence, order: order, fields: fields, pts: packet.pts, dts: packet.dts)
        }
        let refcon = FrameReorder.refcon(generation: packet.generation, sequence: sequence)
        // Discardable: decoded as a reference; the callback gets no image, so nothing is pushed.
        let flags = packet.isDiscardable ? Self.decodeFlags.union(._DoNotOutputFrame) : Self.decodeFlags
        let status = submit(sample, flags: flags, refcon: refcon)
        guard status == noErr else {
            reorder.cancel(sequence: sequence)
            if status == kVTVideoDecoderBadDataErr { return }
            if status == kVTInvalidSessionErr { try resetSession() }
            throw VTError(function: "VTDecompressionSessionDecodeFrame", status: status)
        }
    }

    func drain() throws {
        guard let session else { return }
        VTDecompressionSessionFinishDelayedFrames(session)
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        // Every callback has run; also clears a count VideoToolbox never answered.
        reorder.inFlight.store(0, ordering: .relaxed)
        reorder.finish()
        try checkFailure()
    }

    func flush() {
        guard let session else { return }
        reorder.discarding.store(true, ordering: .releasing)
        // Also emits delayed frames, which are discarded; afterwards no callback is running.
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        reorder.inFlight.store(0, ordering: .relaxed)
        reorder.reset()
        reorder.discarding.store(false, ordering: .releasing)
    }

    private func nextFrameOrder() -> DisplayOrder {
        frameEpoch += 1
        return DisplayOrder(epoch: frameEpoch, poc: 0)
    }

    /// Counts the frame in flight unless VideoToolbox rejects it, in which case no callback follows.
    private func submit(_ sample: CMSampleBuffer, flags: VTDecodeFrameFlags, refcon: UnsafeMutableRawPointer?) -> OSStatus {
        guard let session else { return kVTInvalidSessionErr }
        reorder.inFlight.wrappingAdd(1, ordering: .relaxed)
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, frameRefcon: refcon, infoFlagsOut: nil)
        if status != noErr { reorder.inFlight.wrappingSubtract(1, ordering: .relaxed) }
        return status
    }

    // MARK: Session

    private func makeSession() throws(VTError) -> VTDecompressionSession {
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.output,
            decompressionOutputRefCon: Unmanaged.passUnretained(reorder).toOpaque()
        )
        // `.hardware` is what `support` promised; fail here so the engine falls back instead of decoding in software.
        let specification = requiresHardware
            ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary : nil
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: description,
            decoderSpecification: specification,
            imageBufferAttributes: imageAttributes,
            outputCallback: &callback,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else { throw VTError(function: "VTDecompressionSessionCreate", status: status) }
        // Playback paces decoding, so keep VideoToolbox's realtime priority (the default; explicit because
        // MaximizePowerEfficiency is mutually exclusive with it and meant for background work). The engine decodes in
        // bursts up to its queue high water and then idles, which lets the hardware decoder power down between bursts.
        // Thumbnails are not paced; without realtime they yield to playback.
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
        return session
    }

    /// The system tore the session down (sleep, GPU change): rebuild it and let the core decode again from a keyframe,
    /// since the new session has no references.
    private func resetSession() throws {
        try rebuildSession()
        throw VideoDecoderError.resetRequired
    }

    private func rebuildSession() throws(VTError) {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        // Frames of the torn-down session never come back.
        reorder.inFlight.store(0, ordering: .relaxed)
        reorder.reset()
        session = try makeSession()
    }

    private func checkFailure() throws {
        let status = reorder.failure.exchange(0, ordering: .relaxed)
        guard status != 0 else { return }
        if status == kVTInvalidSessionErr { try resetSession() }
        throw VTError(function: "VTDecompressionOutputCallback", status: status)
    }

    private static let output: VTDecompressionOutputCallback = { refcon, frameRefcon, status, flags, image, _, duration in
        guard let refcon else { return }
        let (generation, sequence) = FrameReorder.decode(refcon: frameRefcon)
        Unmanaged<FrameReorder>.fromOpaque(refcon).takeUnretainedValue()
            .receive(status: status, flags: flags, image: image, duration: duration, generation: generation, sequence: sequence)
    }

    // MARK: Format

    /// `atom` names the configuration record in `format.extradata`; `nil` for codecs without one.
    private static func formatDescription(
        _ format: VideoFormat,
        codecType: CMVideoCodecType,
        atom: String?
    ) throws(VTError) -> CMVideoFormatDescription {
        var extensions: [CFString: Any] = [kCMFormatDescriptionExtension_FullRangeVideo: format.color.range == .full]
        if let atom {
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: Data(format.extradata)] as CFDictionary
        }
        // Color travels in `VideoFrame.color`, not attachments (docs/architecture/engine.md#core-protocols). Given primaries and a
        // transfer function, VideoToolbox builds a CGColorSpace per frame (about 12% of 4K HDR decode CPU, M4 Max); only
        // BT.709 is passed, since VideoToolbox fills it in anyway and passing it is cheaper. Primaries and the matrix stay:
        // leaving out non-BT.709 ones costs 4K HDR about 10% more instructions per frame in both processes.
        let color = format.color
        if color.primaries != .unspecified, let value = CVColorPrimariesGetStringForIntegerCodePoint(Int32(color.primaries.h273)) {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = value.takeUnretainedValue()
        }
        if color.transfer == .bt709 {
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        }
        if color.matrix != .unspecified, let value = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(color.matrix.h273)) {
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = value.takeUnretainedValue()
        }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: Int32(format.size.width),
            height: Int32(format.size.height),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else { throw VTError(function: "CMVideoFormatDescriptionCreate", status: status) }
        return description
    }
}

extension Packet {
    /// Wraps the bytes without copying; the block buffer keeps `owner` alive until VideoToolbox is done (`FreeBlock`
    /// runs on VideoToolbox's thread).
    /// `pts` is `nil` for packets without timestamps; `FrameReorder` gives their frames one.
    func sampleBuffer(pts: MediaTime?, description: CMVideoFormatDescription) throws(VTError) -> CMSampleBuffer {
        guard let base = bytes.baseAddress else { throw VTError(function: "empty packet", status: kCMBlockBufferEmptyBBufErr) }
        var source = CMBlockBufferCustomBlockSource()
        source.version = kCMBlockBufferCustomBlockSourceVersion
        source.FreeBlock = { refcon, _, _ in
            guard let refcon else { return }
            Unmanaged<AnyObject>.fromOpaque(refcon).release()
        }
        // Balanced by FreeBlock. If creation fails, FreeBlock may not run; leaking one packet beats over-releasing it.
        source.refCon = Unmanaged.passRetained(owner as AnyObject).toOpaque()
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: UnsafeMutableRawPointer(mutating: base),
            blockLength: bytes.count,
            blockAllocator: nil,
            customBlockSource: &source,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == noErr, let block else { throw VTError(function: "CMBlockBufferCreateWithMemoryBlock", status: status) }

        var timing = CMSampleTimingInfo(
            duration: duration?.cmTime ?? .invalid,
            presentationTimeStamp: pts?.cmTime ?? .invalid,
            decodeTimeStamp: dts?.cmTime ?? .invalid
        )
        var size = bytes.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: description,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw VTError(function: "CMSampleBufferCreateReady", status: status) }
        return sample
    }
}
