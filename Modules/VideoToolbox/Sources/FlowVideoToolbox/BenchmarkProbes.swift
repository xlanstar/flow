// Only with the `Metrics` trait, so the app does not ship them (docs/benchmark.md#infrastructure).
#if Metrics
import CoreMedia
import CoreVideo
public import FlowMedia
public import FlowModuleAPI
import VideoToolbox

// Video decode work of internal types for Micro benchmarks, reached through contract types only, so the types and
// their frameworks stay internal (docs/architecture/packages.md#boundary-rules).

/// `PictureParser` on the packets of one stream.
@_spi(Benchmark) public final class PictureOrderProbe {
    private let parser: PictureParser

    /// Throws as `VTVideoDecoderFactory.make` would for `format`.
    public init(_ format: VideoFormat) throws {
        parser = try PictureParser(format)
    }

    /// The POC of `packet` (length-prefixed NAL units), in decode order.
    public func poc(of packet: UnsafeRawBufferPointer) -> Int32 {
        parser.picture(of: packet).order.poc
    }
}

/// `FrameReorder` driven as `VTVideoDecoder` and VideoToolbox's callback drive it, every callback with the image of
/// one frame.
@_spi(Benchmark) public final class FrameReorderProbe {
    /// Sequences wrap within it.
    public static let sequenceMask = FrameReorder.sequenceMask

    private let reorder: FrameReorder
    private let image: CVPixelBuffer
    private let duration: CMTime
    private let generation: UInt32

    /// Callbacks carry `frame`'s image, duration, and generation; it also gives the color, geometry, and default
    /// duration.
    public init(sink: any FrameSink, frame: VideoFrame, reorderDepth: Int) {
        reorder = FrameReorder(
            sink: sink, color: frame.color, geometry: frame.geometry, defaultDuration: frame.duration, reorderDepth: reorderDepth
        )
        image = frame.pixelBuffer
        duration = frame.duration.cmTime
        generation = frame.generation
    }

    /// Video decode thread, before submitting packet `sequence`: its POC in the first epoch.
    public func announce(sequence: UInt32, poc: Int32, pts: MediaTime?, dts: MediaTime?) -> Bool {
        reorder.announce(sequence: sequence, order: DisplayOrder(epoch: 0, poc: poc), fields: .progressive, pts: pts, dts: dts)
    }

    /// VideoToolbox's callback for packet `sequence`.
    public func receive(sequence: UInt32) {
        reorder.receive(status: noErr, flags: [], image: image, duration: duration, generation: generation, sequence: sequence)
    }
}

/// `Packet.sampleBuffer`, released right away as VideoToolbox releases it after decoding.
@_spi(Benchmark) public final class SampleBufferProbe {
    private let description: CMVideoFormatDescription

    /// Packets of a stream of `codec` at `size`; wrapping never parses parameter sets, so none are needed.
    public init(codec: CodecID, size: PixelSize) throws {
        let codecType: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: codecType, width: Int32(size.width), height: Int32(size.height), extensions: nil,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else { throw VTError(function: "CMVideoFormatDescriptionCreate", status: status) }
        self.description = description
    }

    /// Wraps `packet` at `pts` without copying.
    public func wrap(_ packet: Packet, pts: MediaTime) throws {
        _ = try packet.sampleBuffer(pts: pts, description: description)
    }
}
#endif
