@_spi(Benchmark) @testable import FlowMetal
import AppKit
import CoreFoundation
import FlowDiagnostics
import FlowMedia
import FlowModuleAPI
import QuartzCore
import Synchronization
import Testing

/// A run loop thread like the core's Render thread.
final class TestRenderThread: Sendable {
    static let name = "Flow.Render.Test"

    // CFRunLoop is not Sendable; CFRunLoopPerformBlock, CFRunLoopWakeUp, and CFRunLoopStop are thread-safe.
    private struct RunLoopBox: @unchecked Sendable {
        let runLoop: CFRunLoop
    }

    private final class State: Sendable {
        let runLoop = Mutex<RunLoopBox?>(nil)
        let stopped = Atomic<Bool>(false)
    }

    private let state = State()

    init() {
        let state = state
        let thread = Thread {
            // swiftlint:disable:next force_unwrapping - Never nil on a running thread.
            let runLoop = CFRunLoopGetCurrent()!
            var context = CFRunLoopSourceContext()
            let source = CFRunLoopSourceCreate(nil, 0, &context)
            CFRunLoopAddSource(runLoop, source, .defaultMode)
            state.runLoop.withLock { $0 = RunLoopBox(runLoop: runLoop) }
            while !state.stopped.load(ordering: .acquiring) {
                CFRunLoopRunInMode(.defaultMode, 1, false)
            }
        }
        thread.name = Self.name
        thread.qualityOfService = .userInteractive
        thread.start()
        while state.runLoop.withLock({ $0 == nil }) {
            usleep(1000)
        }
    }

    func perform(_ block: @escaping @Sendable () -> Void) {
        guard let runLoop = state.runLoop.withLock({ $0?.runLoop }) else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    func stop() {
        state.stopped.store(true, ordering: .releasing)
        if let runLoop = state.runLoop.withLock({ $0?.runLoop }) { CFRunLoopStop(runLoop) }
    }
}

/// Renders one frame per vsync, as the core's render loop does while playing.
// @unchecked Sendable: `pipeline` and `frame` are set before vsync starts and then read only on the Render thread.
final class RenderingClient: PresenterClient, @unchecked Sendable {
    let vsyncs = Atomic<Int>(0)
    let offThreadVSyncs = Atomic<Int>(0)
    let presented = Atomic<Int>(0)
    var pipeline: (any DisplayPipeline)?
    var frame: VideoFrame?
    /// Called once, inside the first vsync that renders, as the core's loop stops vsync once a paused frame is drawn.
    var afterFirstRender: (() -> Void)?

    func vsync(_ timing: VSyncTiming) {
        vsyncs.wrappingAdd(1, ordering: .relaxed)
        if Thread.current.name != TestRenderThread.name { offThreadVSyncs.wrappingAdd(1, ordering: .relaxed) }
        guard let pipeline, let frame else { return }
        pipeline.render(frame, overlay: nil, for: timing)
        afterFirstRender?()
        afterFirstRender = nil
    }

    func displayTargetDidChange() {}

    func frameDidPresent(_: PresentedFrame) {
        presented.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Sends a presenter to the Render thread.
private struct PresenterBox: @unchecked Sendable {
    let presenter: any Presenter
}

extension Metal4Tests {
    @Suite("CAMetalDisplayLink", .enabled(if: NSScreen.main != nil, "Requires a display"))
    @MainActor
    struct DisplayLinkTests {
        /// Runs the main run loop so AppKit and Core Animation commit the window (a test process has no app loop).
        func spin(_ seconds: Double) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        }

        @Test("Display link calls back on the Render thread and stopVSync silences it (PERF-04)")
        func vsyncPresentsAndStops() throws {
            let context = try requireContext()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            window.contentView = view
            _ = NSApplication.shared
            window.orderFrontRegardless()
            window.displayIfNeeded()
            defer { window.orderOut(nil) }

            let client = RenderingClient()
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let size = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: size, format: .nv12, color: .bt709, output: presenter.target.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            presenter.apply(plan.output)
            // No AppKit run loop in a test process: commit the layer tree so drawables reach the screen.
            CATransaction.flush()
            client.frame = try makeFrame(makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 120, cb: 128, cr: 128) }, color: .bt709)

            let thread = TestRenderThread()
            defer { thread.stop() }
            let box = PresenterBox(presenter: presenter)
            let submitted = connection.statistics.framesSubmitted
            thread.perform {
                box.presenter.setFrameRateRange(FrameRateRange(minimum: 60, maximum: 60, preferred: 60))
                box.presenter.startVSync()
            }
            spin(0.5)
            // A test process is not composited: drawables are dropped (presentedTime 0, so no `frameDidPresent`) and
            // the link starves after the first drawables. Pacing and presentation are covered by Benchmarks on screen.
            #expect(client.vsyncs.load(ordering: .relaxed) > 0)
            #expect(client.offThreadVSyncs.load(ordering: .relaxed) == 0)
            #expect(connection.statistics.framesSubmitted > submitted)

            thread.perform { box.presenter.stopVSync() }
            spin(0.1)
            let vsyncs = client.vsyncs.load(ordering: .relaxed)
            let frames = connection.statistics.framesSubmitted
            spin(0.3)
            // Paused: no callbacks and no GPU submissions (PERF-04).
            #expect(client.vsyncs.load(ordering: .relaxed) == vsyncs)
            #expect(connection.statistics.framesSubmitted == frames)
        }

        @Test("Stopping vsync inside the vsync that draws the first frame leaves the display link paused (PERF-04)")
        func stopInsideTheFirstFrame() throws {
            let context = try requireContext()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            window.contentView = view
            _ = NSApplication.shared
            window.orderFrontRegardless()
            window.displayIfNeeded()
            defer { window.orderOut(nil) }

            let client = RenderingClient()
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let size = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: size, format: .nv12, color: .bt709, output: presenter.target.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            presenter.apply(plan.output)
            CATransaction.flush()
            client.frame = try makeFrame(makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 120, cb: 128, cr: 128) }, color: .bt709)
            client.afterFirstRender = { presenter.stopVSync() }

            let thread = TestRenderThread()
            defer { thread.stop() }
            let box = PresenterBox(presenter: presenter)
            thread.perform {
                box.presenter.setFrameRateRange(FrameRateRange(minimum: 60, maximum: 60, preferred: 60))
                box.presenter.startVSync()
            }
            spin(0.5)
            #expect(client.vsyncs.load(ordering: .relaxed) == 1, "The vsync that drew the frame, then none")
            #expect(connection.statistics.framesSubmitted == 1)

            // Started again, the display link paces.
            thread.perform { box.presenter.startVSync() }
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) > 1)
            thread.perform { box.presenter.stopVSync() }
            spin(0.1)
            let vsyncs = client.vsyncs.load(ordering: .relaxed)
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) == vsyncs)
        }

        @Test("The first frame waits for the primed drawables, so none of them presents over it")
        func firstFrameFollowsThePrime() throws {
            let context = try requireContext()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            window.contentView = view
            _ = NSApplication.shared
            window.orderFrontRegardless()
            window.displayIfNeeded()
            defer { window.orderOut(nil) }

            let client = RenderingClient()
            let presenter = try #require(try MetalLayerPresenterFactory().make(view.presentationSurface, client: client) as? MetalLayerPresenter)
            let size = PixelSize(width: 64, height: 32)
            let plan = makePlan(source: size, format: .nv12, color: .bt709, output: presenter.target.size)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            client.pipeline = try connection.makePipeline(plan, nodes: [])
            client.frame = try makeFrame(makePixelBuffer(.nv12, range: .limited, size: size) { _, _ in YCbCr(y: 120, cb: 128, cr: 128) }, color: .bt709)

            // Holds the primed drawables back, as a slow `nextDrawable` would. Nothing throws until it resumes.
            let primeQueue = DispatchQueue(label: "prime")
            primeQueue.suspend()
            presenter.primeLayer(pixelSize: CGSize(width: 640, height: 360), queue: primeQueue)
            #expect(presenter.isPrimed)
            presenter.apply(plan.output)
            CATransaction.flush()

            let thread = TestRenderThread()
            defer { thread.stop() }
            let box = PresenterBox(presenter: presenter)
            thread.perform {
                box.presenter.setFrameRateRange(FrameRateRange(minimum: 60, maximum: 60, preferred: 60))
                box.presenter.startVSync()
            }
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) == 0, "No vsync before the primed drawables are presented")
            #expect(connection.statistics.framesSubmitted == 0)

            primeQueue.resume()
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) > 0)
            #expect(connection.statistics.framesSubmitted > 0)
            thread.perform { box.presenter.stopVSync() }
            spin(0.1)
        }

        @Test("Until a frame is drawn, vsync comes on the Render thread at the nominal interval and stopVSync silences it")
        func vsyncBeforeTheFirstFrame() throws {
            let context = try requireContext()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
            let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
            window.contentView = view
            _ = NSApplication.shared
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            // Draws nothing: no pipeline.
            let client = RenderingClient()
            let presenter = try MetalLayerPresenterFactory().make(view.presentationSurface, client: client)
            let connection = try connect(Metal4DisplayRuntime(context: context), presenter)
            let plan = makePlan(source: PixelSize(width: 64, height: 32), format: .nv12, color: .bt709, output: presenter.target.size)
            presenter.apply(plan.output)

            let thread = TestRenderThread()
            defer { thread.stop() }
            let box = PresenterBox(presenter: presenter)
            thread.perform {
                box.presenter.setFrameRateRange(FrameRateRange(minimum: 60, maximum: 60, preferred: 60))
                box.presenter.startVSync()
            }
            spin(0.5)
            let vsyncs = client.vsyncs.load(ordering: .relaxed)
            #expect((15...35).contains(vsyncs), "About 30 in 0.5 s at 60 Hz")
            #expect(client.offThreadVSyncs.load(ordering: .relaxed) == 0)
            #expect(connection.statistics.framesSubmitted == 0)

            thread.perform { box.presenter.stopVSync() }
            spin(0.1)
            let stopped = client.vsyncs.load(ordering: .relaxed)
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) == stopped)
            thread.perform { box.presenter.startVSync() }
            spin(0.3)
            #expect(client.vsyncs.load(ordering: .relaxed) > stopped)
            thread.perform { box.presenter.stopVSync() }
            spin(0.1)
        }
    }
}
