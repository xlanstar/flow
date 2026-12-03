import AppKit
import AVFoundation
import BenchmarkSupport
import FlowSampling
import SwiftUI

/// The layer under test fills the view; the view is the window's content.
final class VideoView: NSView {
    let videoLayer = AVSampleBufferDisplayLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError()
    }

    override func makeBackingLayer() -> CALayer { videoLayer }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override var isOpaque: Bool { true }
}

/// Window, backdrop, and measurement.
@MainActor
final class Probe {
    private let window: NSWindow
    private let backdrop: NSWindow
    private let style: WindowStyle
    private var view: VideoView
    private var overlayView: NSView?
    private let options: Options

    init(options: Options) {
        let size = options["window"].flatMap(Options.size) ?? CGSize(width: 1280, height: 720)
        backdrop = Windows.backdrop()
        style = options.window
        window = Windows.make(size: size, style: style)
        view = VideoView(frame: CGRect(origin: .zero, size: size))
        Windows.install(view, in: window, style: style)
        window.makeKeyAndOrderFront(nil)
        if options.has("fullscreen") { window.toggleFullScreen(nil) }
        self.options = options
    }

    var backingSize: CGSize { view.convertToBacking(view.bounds).size }

    func run(_ testCase: Case, label: String) async -> Result {
        // A fresh layer per case, so one case's failure or queue does not carry over.
        let view = VideoView(frame: view.frame)
        Windows.install(view, in: window, style: style)
        self.view = view
        view.videoLayer.videoGravity = .resizeAspect
        view.videoLayer.backgroundColor = CGColor.black
        installOverlay(testCase.overlay, in: view)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()

        let size = testCase.size ?? backingSize
        let frames: [CVPixelBuffer]
        do {
            frames = try FrameSet.make(format: testCase.format, size: size, color: testCase.color, pooled: options.has("pool"))
        } catch {
            return Result(label: label, status: "\(error)")
        }
        let feeder = Feeder(
            layer: view.videoLayer,
            view: view,
            frames: frames,
            fps: testCase.fps,
            timing: testCase.timing,
            paced: options.has("paced"),
            linkThread: options.has("link-thread")
        )
        defer { feeder.stop() }

        try? await Task.sleep(for: .seconds(options.number("warmup", 3)))
        let duration = options.number("duration", 5)
        let renderer = view.videoLayer.sampleBufferRenderer
        let startMetrics = await renderer.videoPerformanceMetrics
        let startGPU = GPUSampler.clients()
        let startUsage = try? ProcessSampler.sample()
        let started = ContinuousClock.now
        try? await Task.sleep(for: .seconds(duration))
        let elapsed = ContinuousClock.now - started
        let endGPU = GPUSampler.clients()
        let endUsage = try? ProcessSampler.sample()
        let endMetrics = await renderer.videoPerformanceMetrics
        let headroom = Double(window.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        if let directory = options["screenshots"] { capture(to: URL(filePath: directory).appending(path: "\(label).png")) }

        let seconds = elapsed.inSeconds
        var result = Result(label: label, status: "ok")
        result.headroom = headroom
        if renderer.status == .failed {
            result.status = "failed: \(renderer.error.map { "\($0)" } ?? "unknown")"
        } else if let error = feeder.error {
            result.status = "enqueue: \(error)"
        }
        result.add(metrics: startMetrics, endMetrics)
        result.add(gpu: GPUDelta(start: startGPU, end: endGPU, seconds: seconds))
        if let startUsage, let endUsage {
            let delta = endUsage.delta(since: startUsage)
            result.probeCPU = Double(delta.cpuTimeNanoseconds) / (seconds * 1e7)
            result.footprintMB = Double(endUsage.physFootprint) / 1_048_576
        }
        return result
    }

    /// The renderer's preferred pixel buffer attributes (macOS 26).
    var recommendedAttributes: String {
        "\(view.videoLayer.sampleBufferRenderer.recommendedPixelBufferAttributes)"
    }

    private func installOverlay(_ overlay: Case.Overlay, in view: NSView) {
        overlayView?.removeFromSuperview()
        overlayView = nil
        let frame = CGRect(x: 40, y: 30, width: max(view.bounds.width - 80, 100), height: 64)
        let made: NSView
        switch overlay {
        case .none:
            return
        case .translucent:
            made = NSView(frame: frame)
            made.wantsLayer = true
            made.layer?.backgroundColor = CGColor(gray: 0, alpha: 0.5)
            made.layer?.cornerRadius = 12
        case .hidden:
            made = NSView(frame: view.bounds)
            made.wantsLayer = true
            let gradient = CAGradientLayer()
            gradient.colors = [CGColor(gray: 0, alpha: 0.6), CGColor(gray: 0, alpha: 0)]
            gradient.frame = CGRect(x: 0, y: view.bounds.height - 80, width: view.bounds.width, height: 80)
            made.layer?.addSublayer(gradient)
            made.alphaValue = 0
            made.autoresizingMask = [.width, .height]
            view.addSubview(made)
            overlayView = made
            return
        case .swiftui:
            let hosting = NSHostingView(rootView: HiddenControls())
            hosting.frame = view.bounds
            hosting.autoresizingMask = [.width, .height]
            view.addSubview(hosting)
            overlayView = hosting
            return
        case .material:
            let effect = NSVisualEffectView(frame: frame)
            effect.material = .hudWindow
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 12
            made = effect
        }
        let label = NSTextField(labelWithString: "00:12:34 / 01:23:45")
        label.textColor = .white
        label.frame = CGRect(x: 20, y: 20, width: 300, height: 24)
        made.addSubview(label)
        made.autoresizingMask = [.width]
        view.addSubview(made)
        overlayView = made
    }

    private func capture(to url: URL) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path(percentEncoded: false)]
        try? process.run()
        process.waitUntilExit()
    }
}

/// Hidden SwiftUI controls over the video, as `PlayerView` keeps them.
private struct HiddenControls: View {
    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            RoundedRectangle(cornerRadius: 12).fill(.black.opacity(0.6)).frame(height: 60).padding().opacity(0)
        }
        .overlay(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).frame(height: 80).opacity(0)
        }
    }
}
