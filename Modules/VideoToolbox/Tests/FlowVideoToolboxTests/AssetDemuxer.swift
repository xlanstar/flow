import AVFoundation
import CoreMedia
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Foundation

/// The video track of a fixture read by AVFoundation in passthrough mode: real container packets and avcC / hvcC /
/// vpcC / av1C without depending on another media module. The real FFmpeg → VideoToolbox path is covered by IntegrationTests.
final class AssetDemuxer: Demuxer {
    let tracks: [Track]
    private let packets: [Stored]
    private var next = 0

    /// Packet bytes; also the `Packet.owner`.
    // @unchecked: `bytes` is written once in `init`, then only read.
    private final class Stored: @unchecked Sendable {
        /// Its own allocation: `Data.withUnsafeBytes` may hand out a temporary copy of small (inline) data, which would
        /// not outlive the packet.
        let bytes: UnsafeMutableRawBufferPointer
        let pts: MediaTime
        let dts: MediaTime?
        let duration: MediaTime?
        let isKeyframe: Bool

        init(bytes: [UInt8], pts: MediaTime, dts: MediaTime?, duration: MediaTime?, isKeyframe: Bool) {
            let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 16)
            bytes.withUnsafeBytes { copy.copyMemory(from: $0) }
            self.bytes = copy
            self.pts = pts
            self.dts = dts
            self.duration = duration
            self.isKeyframe = isKeyframe
        }

        deinit {
            bytes.deallocate()
        }
    }

    init(fixture name: String) async throws {
        let asset = try AVURLAsset(url: Fixtures.url(name))
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let description = try await track.load(.formatDescriptions).first
        else { throw MockError(description: "\(name): no video track") }
        var format = try await Self.videoFormat(description, frameRate: Self.frameRate(track.load(.minFrameDuration)))
        // CoreMedia counts one field for an H.264 SPS with frame_mbs_only_flag, as FFmpegDemuxer finds it progressive.
        let fieldCount = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_FieldCount) as? Int
        format.fieldOrder = fieldCount == 1 ? .progressive : nil
        tracks = [Track(index: 0, format: .video(format), duration: nil, isDefault: true)]
        // Passthrough samples carry media times; the edit list maps them to presentation times, as FFmpeg does.
        let edit = try await track.load(.segments).first { !$0.isEmpty }?.timeMapping
        let offset = edit.map { CMTimeSubtract($0.source.start, $0.target.start) } ?? .zero

        // Off the cooperative pool: `copyNextSampleBuffer` blocks, and with every pool thread blocked in parallel tests,
        // AVFoundation never finishes reading. Only that thread uses the track from now on.
        nonisolated(unsafe) let videoTrack = track
        packets = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try Self.read(videoTrack, of: asset, offset: offset, name: name) })
            }
        }
    }

    private static func read(_ track: AVAssetTrack, of asset: AVAsset, offset: CMTime, name: String) throws -> [Stored] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MockError(description: "\(name): cannot read") }
        var packets: [Stored] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0, let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var bytes = [UInt8](repeating: 0, count: length)
            let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &bytes)
            guard status == noErr else { throw MockError(description: "\(name): CMBlockBufferCopyDataBytes \(status)") }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            packets.append(Stored(
                bytes: bytes,
                pts: Self.time(CMSampleBufferGetPresentationTimeStamp(sample), minus: offset) ?? .zero,
                dts: Self.time(CMSampleBufferGetDecodeTimeStamp(sample), minus: offset),
                duration: Self.time(CMSampleBufferGetDuration(sample)),
                isKeyframe: !notSync
            ))
        }
        guard reader.status == .completed else { throw reader.error ?? MockError(description: "\(name): reading failed") }
        return packets
    }

    func setEnabledTracks(_ indices: Set<Int>) {}

    func readPacket() throws -> Packet? {
        guard next < packets.count else { return nil }
        let stored = packets[next]
        next += 1
        // `Stored` owns `bytes` and never mutates it, so the buffer stays valid while the packet lives.
        return Packet(
            trackIndex: 0, pts: stored.pts, dts: stored.dts, duration: stored.duration,
            isKeyframe: stored.isKeyframe, bytes: UnsafeRawBufferPointer(stored.bytes), owner: stored
        )
    }

    /// To the keyframe at or before `time`, in decode order.
    func seek(to time: MediaTime, mode: SeekMode) throws {
        next = packets.indices.last { packets[$0].isKeyframe && packets[$0].pts <= time } ?? 0
    }

    private static func time(_ time: CMTime, minus offset: CMTime = .zero) -> MediaTime? {
        guard time.isNumeric else { return nil }
        let time = CMTimeConvertScale(CMTimeSubtract(time, offset), timescale: time.timescale, method: .default)
        return MediaTime(value: time.value, timescale: time.timescale)
    }

    /// Exact, unlike `nominalFrameRate`; constant-rate fixtures only.
    private static func frameRate(_ frameDuration: CMTime) -> FrameRate? {
        guard frameDuration.isNumeric, frameDuration.value > 0, let frames = Int32(exactly: frameDuration.value) else { return nil }
        return FrameRate(frameDuration.timescale, frames)
    }

    private static func videoFormat(_ description: CMFormatDescription, frameRate: FrameRate?) throws -> VideoFormat {
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Any]
        let size = PixelSize(width: Int(dimensions.width), height: Int(dimensions.height))
        let color = color(description)
        switch CMFormatDescriptionGetMediaSubType(description) {
        case kCMVideoCodecType_H264:
            guard let avcC = (atoms?["avcC"] as? Data).map(Array.init), avcC.count > 1 else { throw MockError(description: "no avcC") }
            // H.264 fixtures are 4:2:0 8-bit, except h264-gray.mp4.
            return VideoFormat(
                codec: .h264, profile: Int(avcC[1]), chromaFormat: .yuv420, chromaBitDepth: 8, size: size,
                color: color, frameRate: frameRate, extradata: avcC
            )
        case kCMVideoCodecType_HEVC:
            // hvcC: general_profile_idc in byte 1, chroma_format_idc in byte 16, bitDepth{Luma,Chroma}Minus8 in bytes 17, 18.
            guard let hvcC = (atoms?["hvcC"] as? Data).map(Array.init), hvcC.count > 18 else { throw MockError(description: "no hvcC") }
            return VideoFormat(
                codec: .hevc, profile: Int(hvcC[1] & 0x1F), bitDepth: Int(hvcC[17] & 0x07) + 8,
                chromaFormat: ChromaFormat(chromaFormatIDC: Int(hvcC[16] & 0x03)), chromaBitDepth: Int(hvcC[18] & 0x07) + 8,
                size: size, color: color, frameRate: frameRate, extradata: hvcC
            )
        case kCMVideoCodecType_VP9:
            // vpcC: version and flags, then profile, level, and bitDepth << 4 | chromaSubsampling << 1 | fullRange.
            guard let vpcC = (atoms?["vpcC"] as? Data).map(Array.init), vpcC.count == 12 else { throw MockError(description: "no vpcC") }
            let depth = Int(vpcC[6] >> 4)
            // The fixtures are 4:2:0 (chromaSubsampling 0 or 1).
            guard vpcC[6] >> 1 & 0x07 <= 1 else { throw MockError(description: "VP9 fixtures are 4:2:0") }
            return VideoFormat(
                codec: .vp9, profile: Int(vpcC[4]), level: Int(vpcC[5]), bitDepth: depth, chromaFormat: .yuv420,
                chromaBitDepth: depth, size: size, color: color, frameRate: frameRate, extradata: vpcC
            )
        case kCMVideoCodecType_AV1:
            // av1C: marker and version, then seq_profile << 5 | seq_level_idx_0, and seq_tier_0 << 7 | high_bitdepth << 6 |
            // twelve_bit << 5 | mono_chrome << 4 | chroma subsampling and sample position.
            guard let av1C = (atoms?["av1C"] as? Data).map(Array.init), av1C.count >= 4 else { throw MockError(description: "no av1C") }
            let depth = av1C[2] & 0x40 == 0 ? 8 : av1C[2] & 0x20 == 0 ? 10 : 12
            // The fixtures are Main: 4:2:0 or monochrome.
            let isMonochrome = av1C[2] & 0x10 != 0
            return VideoFormat(
                codec: .av1, profile: Int(av1C[1] >> 5), level: Int(av1C[1] & 0x1F), bitDepth: depth,
                chromaFormat: isMonochrome ? .monochrome : .yuv420, chromaBitDepth: isMonochrome ? nil : depth, size: size, color: color,
                frameRate: frameRate, extradata: av1C
            )
        case kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes4444:
            // As FFmpeg's demuxer reports the fixtures: 422 Proxy and HQ are 4:2:2 10-bit, 4444 is 4:4:4 12-bit.
            let type = CMFormatDescriptionGetMediaSubType(description)
            let is4444 = type == kCMVideoCodecType_AppleProRes4444
            return VideoFormat(
                codec: .prores, codecTag: type.byteSwapped, bitDepth: is4444 ? 12 : 10, chromaFormat: is4444 ? .yuv444 : .yuv422,
                chromaBitDepth: is4444 ? 12 : 10, size: size, color: color, frameRate: frameRate
            )
        default:
            throw MockError(description: "unsupported codec")
        }
    }

    /// From the `colr` box, so HDR fixtures reach the decoder as HDR; BT.709 limited range where it is missing.
    private static func color(_ description: CMFormatDescription) -> ColorInfo {
        func code(_ key: CFString, _ codePoint: (CFString?) -> Int32) -> Int? {
            (CMFormatDescriptionGetExtension(description, extensionKey: key) as? String).map { Int(codePoint($0 as CFString)) }
        }
        var color = ColorInfo.bt709
        if let code = code(kCMFormatDescriptionExtension_ColorPrimaries, CVColorPrimariesGetIntegerCodePointForString) {
            color.primaries = ColorPrimaries(h273: code)
        }
        if let code = code(kCMFormatDescriptionExtension_TransferFunction, CVTransferFunctionGetIntegerCodePointForString) {
            color.transfer = TransferCharacteristics(h273: code)
        }
        if let code = code(kCMFormatDescriptionExtension_YCbCrMatrix, CVYCbCrMatrixGetIntegerCodePointForString) {
            color.matrix = MatrixCoefficients(h273: code)
        }
        if CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool == true {
            color.range = .full
        }
        return color
    }
}
