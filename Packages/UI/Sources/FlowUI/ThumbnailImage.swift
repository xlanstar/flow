import AppKit
import FlowPlayerAPI
import SwiftUI

/// A `VideoThumbnail` as layer contents: the compositor reads its IOSurface, tagged with its color space, without a copy.
struct ThumbnailImage: NSViewRepresentable {
    let thumbnail: VideoThumbnail

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // Layer-hosting, so AppKit never redraws over the contents.
        view.layer = CALayer()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.layer?.contents = thumbnail.contents
    }
}
