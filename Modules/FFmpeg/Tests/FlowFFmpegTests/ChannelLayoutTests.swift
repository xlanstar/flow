@testable import FlowFFmpeg
import FlowMedia
import libavutil
import Testing

/// `AVChannelLayout` ↔ `ChannelLayout`.
struct ChannelLayoutTests {
    /// `channels` in custom order.
    static func custom(_ channels: [AVChannel], _ body: (AVChannelLayout) -> Void) {
        var layout = AVChannelLayout()
        defer { av_channel_layout_uninit(&layout) }
        #expect(av_channel_layout_custom_init(&layout, Int32(channels.count)) == 0)
        for (index, channel) in channels.enumerated() {
            layout.u.map[index].id = channel
        }
        body(layout)
    }

    @Test func nativeOrderKeepsThePositions() {
        var layout = AVChannelLayout()
        defer { av_channel_layout_uninit(&layout) }
        // 5.1 (side).
        av_channel_layout_from_mask(&layout, 0x60F)
        let expected: ChannelPositions = [.frontLeft, .frontRight, .frontCenter, .lowFrequency, .sideLeft, .sideRight]
        #expect(ChannelLayout(layout) == .positions(expected))
        #expect(ChannelLayout(layout).channelCount == 6)
    }

    @Test func customOrderInBitOrderBecomesPositions() {
        Self.custom([AV_CHAN_FRONT_LEFT, AV_CHAN_FRONT_RIGHT]) { #expect(ChannelLayout($0) == .stereo) }
    }

    @Test func otherOrdersKeepOnlyTheCount() {
        Self.custom([AV_CHAN_FRONT_RIGHT, AV_CHAN_FRONT_LEFT]) { #expect(ChannelLayout($0) == .unknown(count: 2)) }
        var unspecified = AVChannelLayout()
        unspecified.order = AV_CHANNEL_ORDER_UNSPEC
        unspecified.nb_channels = 3
        #expect(ChannelLayout(unspecified) == .unknown(count: 3))
        #expect(ChannelLayout(AVChannelLayout()) == .unknown(count: 0))
    }

    /// Positions go back as the mask; a count alone as FFmpeg's default for it.
    @Test func writesTheLayout() {
        var layout = AVChannelLayout()
        defer { av_channel_layout_uninit(&layout) }
        ChannelLayout.positions([.frontLeft, .backCenter]).write(to: &layout)
        #expect(layout.order == AV_CHANNEL_ORDER_NATIVE)
        #expect(layout.u.mask == 0x101)
        av_channel_layout_uninit(&layout)
        ChannelLayout.unknown(count: 6).write(to: &layout)
        var surround = AVChannelLayout()
        av_channel_layout_default(&surround, 6)
        #expect(av_channel_layout_compare(&layout, &surround) == 0)
    }
}
