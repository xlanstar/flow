import AppKit
import AVFoundation
import CoreMedia
import QuartzCore

/// Enqueues the frame set; one per case.
@MainActor
final class Feeder: NSObject {
    private let renderer: AVSampleBufferVideoRenderer
    private let frames: [CVPixelBuffer]
    private let fps: Double
    private let timing: Case.Timing
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var next = 0
    private var failure: String?
    private var threaded: ThreadedFeed?

    /// - Parameters:
    ///   - paced: Display link callbacks at the content rate, as Flow's `FramePacing` asks when the top refresh rate is
    ///     a multiple of it.
    ///   - linkThread: The display link on its own run loop thread, as Flow's Render thread.
    init(
        layer: AVSampleBufferDisplayLayer,
        view: NSView,
        frames: [CVPixelBuffer],
        fps: Double,
        timing: Case.Timing,
        paced: Bool,
        linkThread: Bool
    ) {
        renderer = layer.sampleBufferRenderer
        self.frames = frames
        self.fps = fps
        self.timing = timing
        super.init()
        switch timing {
        case .immediate:
            let range = paced ? CAFrameRateRange(minimum: Float(fps), maximum: 120, preferred: Float(fps)) : .default
            if linkThread {
                threaded = ThreadedFeed(view: view, renderer: renderer, frames: frames, fps: fps, range: range)
            } else {
                let link = view.displayLink(target: self, selector: #selector(tick))
                link.preferredFrameRateRange = range
                link.add(to: .main, forMode: .common)
                self.link = link
            }
        case .timebase:
            var timebase: CMTimebase?
            CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
            if let timebase {
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 1)
                layer.controlTimebase = timebase
            }
            let feed = TimebaseFeed(renderer: renderer, frames: frames, fps: fps)
            renderer.requestMediaDataWhenReady(on: feed.queue) { feed.fill() }
        }
    }

    var error: String? { failure }

    func stop() {
        threaded?.stop()
        link?.invalidate()
        link = nil
        renderer.stopRequestingMediaData()
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    @objc private func tick(_ link: CADisplayLink) {
        if start == 0 { start = link.targetTimestamp }
        let due = Int(((link.targetTimestamp - start) * fps).rounded(.down))
        guard due >= next else { return }
        next = due + 1
        let duration = CMTime(seconds: 1 / fps, preferredTimescale: 90_000)
        let pts = CMTime(seconds: Double(due) / fps, preferredTimescale: 90_000)
        do {
            try renderer.enqueue(FrameSet.sampleBuffer(frames[due % frames.count], pts: pts, duration: duration, immediate: true))
        } catch {
            failure = "\(error)"
        }
    }
}

/// A display link on its own run loop thread enqueuing each due frame with `DisplayImmediately`.
// @unchecked Sendable: state is touched only on `thread` after init.
private final class ThreadedFeed: NSObject, @unchecked Sendable {
    private let renderer: AVSampleBufferVideoRenderer
    private let frames: [CVPixelBuffer]
    private let fps: Double
    private var link: CADisplayLink?
    private var start: CFTimeInterval = 0
    private var next = 0

    @MainActor
    init(view: NSView, renderer: AVSampleBufferVideoRenderer, frames: [CVPixelBuffer], fps: Double, range: CAFrameRateRange) {
        self.renderer = renderer
        self.frames = frames
        self.fps = fps
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = range
        self.link = link
        let thread = Thread { [self] in
            self.link?.add(to: .current, forMode: .common)
            while !Thread.current.isCancelled {
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            }
        }
        thread.name = "Compositing.link"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        link?.invalidate()
    }

    @objc func tick(_ link: CADisplayLink) {
        if start == 0 { start = link.targetTimestamp }
        let due = Int(((link.targetTimestamp - start) * fps).rounded(.down))
        guard due >= next else { return }
        next = due + 1
        let duration = CMTime(seconds: 1 / fps, preferredTimescale: 90_000)
        let pts = CMTime(seconds: Double(due) / fps, preferredTimescale: 90_000)
        if let sample = try? FrameSet.sampleBuffer(frames[due % frames.count], pts: pts, duration: duration, immediate: true) {
            renderer.enqueue(sample)
        }
    }
}

/// `requestMediaDataWhenReady` feed for `.timebase`; touched only on `queue`.
// @unchecked Sendable: state is confined to `queue`.
private final class TimebaseFeed: @unchecked Sendable {
    let queue = DispatchQueue(label: "Compositing.feed")
    private let renderer: AVSampleBufferVideoRenderer
    private let frames: [CVPixelBuffer]
    private let fps: Double
    private var next = 0

    init(renderer: AVSampleBufferVideoRenderer, frames: [CVPixelBuffer], fps: Double) {
        self.renderer = renderer
        self.frames = frames
        self.fps = fps
    }

    func fill() {
        let duration = CMTime(seconds: 1 / fps, preferredTimescale: 90_000)
        while renderer.isReadyForMoreMediaData {
            let pts = CMTime(seconds: Double(next) / fps, preferredTimescale: 90_000)
            guard let sample = try? FrameSet.sampleBuffer(frames[next % frames.count], pts: pts, duration: duration, immediate: false)
            else { return }
            renderer.enqueue(sample)
            next += 1
        }
    }
}
