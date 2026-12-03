import FlowMedia
import libavutil

extension ChannelLayout {
    /// `layout` in native order, or a custom order FFmpeg can losslessly retype to it; other orders keep only the count.
    init(_ layout: AVChannelLayout) {
        var native = AVChannelLayout()
        defer { av_channel_layout_uninit(&native) }
        var source = layout
        if layout.order == AV_CHANNEL_ORDER_CUSTOM, av_channel_layout_copy(&native, &source) == 0,
           av_channel_layout_retype(&native, AV_CHANNEL_ORDER_NATIVE, Int32(AV_CHANNEL_LAYOUT_RETYPE_FLAG_LOSSLESS)) == 0 {
            self = .positions(ChannelPositions(rawValue: native.u.mask))
            return
        }
        self = layout.order == AV_CHANNEL_ORDER_NATIVE
            ? .positions(ChannelPositions(rawValue: layout.u.mask))
            : .unknown(count: Int(max(layout.nb_channels, 0)))
    }

    /// Sets `layout`, which must be uninitialized or zeroed. Unknown positions get FFmpeg's default for the count, the
    /// one guess the resampler can mix down from.
    func write(to layout: inout AVChannelLayout) {
        switch self {
        case .positions(let positions): av_channel_layout_from_mask(&layout, positions.rawValue)
        case .unknown(let count): av_channel_layout_default(&layout, Int32(count))
        }
    }
}
