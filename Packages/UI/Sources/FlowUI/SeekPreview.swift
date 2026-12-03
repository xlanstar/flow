import FlowMedia
import FlowPlayerAPI
import SwiftUI

/// Above the seek bar while the pointer is over it: the thumbnail and time under the pointer.
struct SeekPreview: View {
    let model: PlayerModel
    let time: MediaTime
    /// The pointer's x in the seek bar, and the bar's width; the preview centers on the pointer within the bar.
    let location: Double
    let barWidth: Double
    @State private var thumbnail: VideoThumbnail?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: PlayerDesign.seekPreviewPadding) {
            if let thumbnail {
                ThumbnailImage(thumbnail: thumbnail)
                    .frame(width: Double(thumbnail.size.width) / displayScale, height: Double(thumbnail.size.height) / displayScale)
            }
            Text(TimeFormatting.clock(time, duration: model.duration))
                .font(.caption)
                .monospacedDigit()
        }
        .padding(PlayerDesign.seekPreviewPadding)
        .background(
            .black.opacity(reduceTransparency ? 1 : PlayerDesign.controlBarOpacity),
            in: .rect(cornerRadius: PlayerDesign.seekPreviewCornerRadius)
        )
        .fixedSize()
        // Not `alignmentGuide`: the overlay's `if` drops explicit guides, pinning the preview to the bar's leading edge.
        .visualEffect { [location, barWidth] content, proxy in
            let size = proxy.size
            return content.offset(
                x: min(max(location - size.width / 2, 0), max(barWidth - size.width, 0)),
                y: -size.height - PlayerDesign.seekPreviewSpacing
            )
        }
        .task(id: time, loadThumbnail)
    }

    /// Keeps the previous thumbnail until the next one arrives, so moving the pointer does not flicker.
    private func loadThumbnail() async {
        if let loaded = await model.thumbnail(at: time, scale: displayScale) { thumbnail = loaded }
    }
}
