@testable import FlowVideoToolbox
import CoreMedia
import CoreVideo
import FlowMedia
import FlowModuleAPI
import Testing
import VideoToolbox

/// What the factory takes and the layout it asks for (docs/architecture/engine.md#decoding).
extension VTVideoDecoderTests {
    @Test func supportMatrix() {
        let size = PixelSize(width: 1920, height: 1080)
        func format(_ codec: CodecID, profile: Int? = nil, depth: Int = 8, chroma: ChromaFormat = .yuv420, extradata: [UInt8] = [1]) -> VideoFormat {
            VideoFormat(codec: codec, profile: profile, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: depth, size: size, extradata: extradata)
        }
        #expect(factory.support(for: format(.h264, profile: 100)) == .hardware)
        #expect(factory.support(for: format(.h264, profile: 100, chroma: .monochrome)) == .hardware)
        #expect(factory.support(for: format(.h264, profile: 66)) == .hardware)
        #expect(factory.support(for: format(.hevc, profile: 2, depth: 10)) == .hardware)
        #expect(factory.support(for: format(.hevc, profile: 3)) == .hardware, "Main Still Picture")
        #expect(factory.support(for: format(.hevc, profile: 4, chroma: .yuv422)) == .hardware)
        #expect(factory.support(for: format(.h264, profile: 110, depth: 10)) == .none(reason: "H.264 profile 110 is not supported"))
        #expect(factory.support(for: format(.h264, profile: 100, depth: 10)) == .none(reason: "10-bit is not supported"))
        #expect(factory.support(for: format(.hevc, profile: 5, chroma: .yuv444)) == .none(reason: "HEVC profile 5 is not supported"))
        #expect(factory.support(for: format(.hevc, profile: 4, depth: 12, chroma: .yuv422)) == .none(reason: "12-bit is not supported"))
        #expect(factory.support(for: format(CodecID("vp8"))) == .none(reason: "vp8 is not supported"))
        #expect(factory.support(for: format(.h264, extradata: [])) == .none(reason: "no configuration record"))
    }

    /// Main at 8 or 10 bits, 4:2:0 or monochrome; High (4:4:4) and Professional (4:2:2, 12-bit) go to dav1d.
    @Test func av1Support() {
        func format(profile: Int, depth: Int = 8, chroma: ChromaFormat = .yuv420, extradata: [UInt8] = [0x81]) -> VideoFormat {
            VideoFormat(
                codec: .av1, profile: profile, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: chroma == .monochrome ? nil : depth,
                size: PixelSize(width: 3840, height: 2160), extradata: extradata
            )
        }
        // Past the profile, reasons need the hardware decoder.
        func expected(_ reason: String? = nil) -> DecoderSupport {
            guard VTVideoDecoderFactory.hardwareAV1 else { return .none(reason: "no hardware AV1 decoder") }
            return reason.map { .none(reason: $0) } ?? .hardware
        }
        #expect(factory.support(for: format(profile: 0)) == expected())
        #expect(factory.support(for: format(profile: 0, depth: 10)) == expected())
        #expect(factory.support(for: format(profile: 0, chroma: .monochrome)) == expected())
        #expect(factory.support(for: format(profile: 0, depth: 10, chroma: .monochrome)) == expected())
        #expect(factory.support(for: format(profile: 1, chroma: .yuv444)) == .none(reason: "AV1 profile 1 is not supported"))
        #expect(factory.support(for: format(profile: 2, depth: 10, chroma: .yuv422)) == .none(reason: "AV1 profile 2 is not supported"))
        #expect(factory.support(for: format(profile: 0, extradata: [])) == expected("no configuration record"))
    }

    /// Profiles 0 and 2 at 8 or 10 bits; the rest goes to software decoders.
    @Test func vp9Support() {
        let size = PixelSize(width: 3840, height: 2160)
        func format(profile: Int, depth: Int = 8, chroma: ChromaFormat = .yuv420, extradata: [UInt8] = [1]) -> VideoFormat {
            VideoFormat(codec: .vp9, profile: profile, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: depth, size: size, extradata: extradata)
        }
        // Past the profile, reasons need the hardware decoder.
        func expected(_ reason: String? = nil) -> DecoderSupport {
            guard VTVideoDecoderFactory.hardwareVP9 else { return .none(reason: "no hardware VP9 decoder") }
            return reason.map { .none(reason: $0) } ?? .hardware
        }
        #expect(factory.support(for: format(profile: 0)) == expected())
        #expect(factory.support(for: format(profile: 2, depth: 10)) == expected())
        #expect(factory.support(for: format(profile: 1, chroma: .yuv444)) == .none(reason: "VP9 profile 1 is not supported"))
        #expect(factory.support(for: format(profile: 3, depth: 10, chroma: .yuv422)) == .none(reason: "VP9 profile 3 is not supported"))
        #expect(factory.support(for: format(profile: 2, depth: 12)) == expected("12-bit is not supported"))
        #expect(factory.support(for: format(profile: 0, extradata: [])) == expected("no configuration record"))
    }

    /// ProRes needs no configuration record; the fourcc picks the codec type, and RAW is not taken.
    @Test func proResSupport() throws {
        func format(_ tag: String, depth: Int = 10, chroma: ChromaFormat = .yuv422) -> VideoFormat {
            VideoFormat(
                codec: .prores, codecTag: tag.utf8.reversed().reduce(0) { $0 << 8 | UInt32($1) }, bitDepth: depth, chromaFormat: chroma,
                chromaBitDepth: depth, size: PixelSize(width: 1920, height: 1080)
            )
        }
        let expected: DecoderSupport = VTIsHardwareDecodeSupported(kCMVideoCodecType_AppleProRes422) ? .hardware : .software
        for tag in ["apco", "apcs", "apcn", "apch"] {
            #expect(factory.support(for: format(tag)) == expected, "\(tag)")
            #expect(VTVideoDecoderFactory.proResCodecType(format(tag)) == tag.utf8.reduce(0) { $0 << 8 | UInt32($1) })
        }
        #expect(factory.support(for: format("ap4h", depth: 12, chroma: .yuv444)) == expected)
        #expect(try VTVideoDecoderFactory.outputFormat(for: format("ap4x", depth: 12, chroma: .yuv444)) == .p416)
        #expect(try VTVideoDecoderFactory.outputFormat(for: format("apch")) == .p216)
        #expect(factory.support(for: format("aprn")) == .none(reason: "ProRes aprn is not supported"))
        #expect(factory.support(for: format("apch", chroma: .yuv420)) == .none(reason: "prores 4:2:0 is not supported"))
        #expect(factory.support(for: format("apch", depth: 8)) == .none(reason: "8-bit is not supported"))
    }

    /// AV1 as HEVC: 10-bit 4:2:0 converted from the packed `p420` at 1080p (M4 Max).
    @Test(.requiresHardwareAV1, arguments: [
        (ChromaFormat.yuv420, 8, VideoPixelFormat.nv12, true),
        (.yuv420, 10, .p010, false),
        (.monochrome, 8, .gray, true),
        (.monochrome, 10, .gray10, true),
    ])
    func av1OutputLayout(_ chroma: ChromaFormat, _ depth: Int, _ layout: VideoPixelFormat, _ native: Bool) throws {
        let format = VideoFormat(
            codec: .av1, profile: 0, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: chroma == .monochrome ? nil : depth,
            size: PixelSize(width: 1920, height: 1080), extradata: [0x81]
        )
        #expect(try VTVideoDecoderFactory.outputFormat(for: format) == layout)
        #expect(VTVideoDecoder.outputIsNative(format) == native)
        #expect(VTVideoDecoder.reorderDepth(format) == 0, "One shown frame per temporal unit, in decode order")
    }

    /// Monochrome as luma only at its depth; HEVC format range extensions in their own subsampling.
    @Test(arguments: [
        (CodecID.h264, ChromaFormat.monochrome, 8, VideoPixelFormat.gray, true),
        (.hevc, .yuv420, 8, .nv12, true),
        (.hevc, .yuv420, 10, .p010, false),
        (.hevc, .monochrome, 8, .gray, true),
        (.hevc, .monochrome, 10, .gray10, true),
        (.hevc, .yuv422, 8, .nv16, true),
        (.hevc, .yuv422, 10, .p210, false),
        (.hevc, .yuv444, 8, .nv24, true),
        (.hevc, .yuv444, 10, .p410, false),
    ])
    func outputLayout(_ codec: CodecID, _ chroma: ChromaFormat, _ depth: Int, _ layout: VideoPixelFormat, _ native: Bool) throws {
        let format = VideoFormat(
            codec: codec, profile: codec == .h264 ? 100 : 4, bitDepth: depth, chromaFormat: chroma, chromaBitDepth: depth,
            size: PixelSize(width: 1920, height: 1080), extradata: [1]
        )
        #expect(try VTVideoDecoderFactory.outputFormat(for: format) == layout)
        #expect(VTVideoDecoder.outputIsNative(format) == native)
    }

    /// RGB (the identity matrix, no chroma format) comes out as HEVC 4:4:4 does, G, B, R in the Y', Cb, Cr planes;
    /// H.264 and VP9 code it only in profiles VideoToolbox does not take.
    @Test func rgbAsYCbCrPlanes() throws {
        func format(_ codec: CodecID, profile: Int, depth: Int) -> VideoFormat {
            VideoFormat(
                codec: codec, profile: profile, bitDepth: depth, chromaFormat: nil, chromaBitDepth: nil,
                size: PixelSize(width: 1920, height: 1080), color: ColorInfo(matrix: .identity, range: .full), extradata: [1]
            )
        }
        #expect(try VTVideoDecoderFactory.outputFormat(for: format(.hevc, profile: 4, depth: 8)) == .nv24)
        #expect(try VTVideoDecoderFactory.outputFormat(for: format(.hevc, profile: 4, depth: 10)) == .p410)
        #expect(factory.support(for: format(.h264, profile: 244, depth: 8)) == .none(reason: "H.264 profile 244 is not supported"))
        #expect(factory.support(for: format(.vp9, profile: 1, depth: 8)) == .none(reason: "VP9 profile 1 is not supported"))
    }

    /// 4:1:1, 4:4:0, and unknown; H.264 also 4:2:2 and 4:4:4 (High 4:2:2 / 4:4:4 profiles are not taken).
    @Test(arguments: [CodecID.h264, .hevc], [
        ChromaFormat?.some(.subsampled(log2Horizontal: 2, log2Vertical: 0)), .subsampled(log2Horizontal: 0, log2Vertical: 1),
        .yuv422, .yuv444, nil,
    ])
    func rejectsLayoutsWithoutDecoder(codec: CodecID, chroma: ChromaFormat?) {
        let format = VideoFormat(
            codec: codec, profile: codec == .h264 ? 100 : 4, chromaFormat: chroma, chromaBitDepth: 8,
            size: PixelSize(width: 1920, height: 1080), extradata: [1]
        )
        guard let chroma else {
            #expect(factory.support(for: format) == .none(reason: "unknown chroma format"))
            return
        }
        if codec == .hevc, ChromaSubsampling(chroma) != nil {
            #expect(factory.support(for: format) == .hardware)
            return
        }
        let reason = "\(codec) \(chroma) is not supported"
        #expect(factory.support(for: format) == .none(reason: reason))
        #expect(throws: Unsupported(reason)) { try factory.make(format, sink: RecordingSink()) }
    }

    /// docs/architecture/engine.md#decoding: declined in `support` when the display lacks the layout, and `make` throws.
    @Test func declinesWithoutAnAcceptedLayout() throws {
        let format = VideoFormat(
            codec: .hevc, profile: 4, bitDepth: 10, chromaFormat: .yuv422, chromaBitDepth: 10,
            size: PixelSize(width: 1920, height: 1080), extradata: [1]
        )
        let accepting: Set<VideoPixelFormat> = [.nv12, .p010]
        let reason = "no accepted layout for 10-bit 4:2:2"
        #expect(factory.support(for: format, accepting: accepting) == .none(reason: reason))
        #expect(throws: Unsupported(reason)) { try factory.make(format, accepting: accepting, heldFrames: 8, sink: RecordingSink()) }
        #expect(throws: Unsupported(reason)) { try factory.makeBackground(format, accepting: accepting, heldFrames: 8, sink: RecordingSink()) }
        #expect(try VTVideoDecoderFactory.outputFormat(for: format, accepting: [.p210]) == .p210)
        // A format VideoToolbox does not take keeps its own reason.
        let vp8 = VideoFormat(codec: CodecID("vp8"), chromaFormat: .yuv420, chromaBitDepth: 8, size: format.size, extradata: [1])
        #expect(factory.support(for: vp8, accepting: []) == .none(reason: "vp8 is not supported"))
    }

    @Test func rejectsMismatchedChromaDepth() {
        let format = VideoFormat(
            codec: .hevc, profile: 2, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: 8,
            size: PixelSize(width: 1920, height: 1080), extradata: [1]
        )
        #expect(factory.support(for: format) == .none(reason: "chroma bit depth 8 differs from luma 10"))
    }

    /// The chroma pattern of scripts/make-fixtures.sh arrives as encoded: interleaved CbCr, one pair per chroma sample,
    /// 10-bit in the high bits.
    /// The RGB pattern arrives the same way: G, B, R where Y', Cb, Cr go.
    @Test(arguments: ["hevc-yuv422.mp4", "hevc10-yuv422.mp4", "hevc-yuv444.mp4", "hevc10-yuv444.mp4", "hevc-gbr.mp4", "hevc10-gbr.mp4"])
    func rangeExtensionPlanesHoldTheSource(_ fixture: String) async throws {
        let clip = try await open(fixture)
        let sink = RecordingSink()
        let decoder = try factory.make(clip.format, sink: sink)
        try feed(clip, to: decoder, generation: 1, limit: 1)
        try decoder.drain()
        let buffer = try #require(sink.snapshot.first?.pixelBuffer)
        let scale = clip.format.bitDepth == 10 ? 4 << 6 : 1
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        func sample(plane: Int, x: Int, y: Int) throws -> Int {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let row = base + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            return scale == 1 ? Int(row.load(fromByteOffset: x, as: UInt8.self)) : Int(row.load(fromByteOffset: x * 2, as: UInt16.self))
        }
        let chromaWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
        #expect(chromaWidth == (clip.format.chromaFormat == .yuv422 ? 160 : 320))
        #expect(CVPixelBufferGetHeightOfPlane(buffer, 1) == 180)
        for y in [0, 1, 90, 179] {
            #expect(try sample(plane: 0, x: 7, y: y) == (60 + y / 2) * scale)
            for column in [0, 1, 2, chromaWidth - 1] {
                let (cb, cr) = column.isMultiple(of: 2) ? (80, 176) : (176, 80)
                #expect(try sample(plane: 1, x: column * 2, y: y) == cb * scale, "Cb at \(column), \(y)")
                #expect(try sample(plane: 1, x: column * 2 + 1, y: y) == cr * scale, "Cr at \(column), \(y)")
            }
        }
    }
}
