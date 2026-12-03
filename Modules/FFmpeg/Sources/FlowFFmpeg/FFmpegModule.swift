public import FlowModuleAPI

/// Registers the libavformat demuxer and the libavcodec video, audio, and subtitle decoders.
public final class FFmpegModule: FlowModule {
    public static let id = "dev.lanstar.flow.ffmpeg"
    public static let name = "FFmpeg"

    public init() {}

    @MainActor
    public func activate(_ context: ModuleContext) throws {
        try context.components.register(FFmpegDemuxerFactory())
        try context.components.register(FFmpegVideoDecoderFactory())
        try context.components.register(FFmpegAudioDecoderFactory())
        try context.components.register(FFmpegSubtitleDecoderFactory())
    }

    @MainActor
    public func deactivate() {}
}
