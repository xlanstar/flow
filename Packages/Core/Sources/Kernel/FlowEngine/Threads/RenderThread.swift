import CoreFoundation
import Foundation
import Synchronization

/// The Render thread (docs/architecture/engine.md#thread-model): a run loop the presenter's display link attaches to.
final class RenderThread: Sendable {
    // CFRunLoop is not marked Sendable; CFRunLoopPerformBlock and CFRunLoopWakeUp are thread-safe.
    private struct RunLoopRef: @unchecked Sendable {
        let runLoop: CFRunLoop
    }

    private final class StopFlag: Sendable {
        let flag = Atomic<Bool>(false)
    }

    private let thread: DataThread
    private let runLoop: RunLoopRef
    private let stopFlag: StopFlag
    /// Set with the stop request. Blocks queued before it run on the thread; later ones run on the caller, since a
    /// block queued after the run loop exits would never run (and `run` would never return).
    private let stopped = Mutex<Bool>(false)

    /// Starts the thread and returns once its run loop accepts work.
    static func start(name: String = "Flow.Render") async -> RenderThread {
        let stopping = StopFlag()
        let ready = Mutex<CheckedContinuation<RunLoopRef, Never>?>(nil)
        let thread = DataThread(name: name, qualityOfService: .userInteractive) {
            // swiftlint:disable:next force_unwrapping - Imported as IUO; never nil on a running thread.
            let runLoop = CFRunLoopGetCurrent()!
            // An empty source keeps the run loop alive while no display link is attached.
            var context = CFRunLoopSourceContext()
            let source = CFRunLoopSourceCreate(nil, 0, &context)
            CFRunLoopAddSource(runLoop, source, .defaultMode)
            ready.withLock { $0.take() }?.resume(returning: RunLoopRef(runLoop: runLoop))
            while !stopping.flag.load(ordering: .acquiring) {
                CFRunLoopRunInMode(.defaultMode, 3600, false)
            }
            // Blocks queued before the stop request that the last pass did not reach.
            CFRunLoopRunInMode(.defaultMode, 0, false)
            CFRunLoopRemoveSource(runLoop, source, .defaultMode)
        }
        let runLoop = await withCheckedContinuation { continuation in
            ready.withLock { $0 = continuation }
            thread.start()
        }
        return RenderThread(thread: thread, runLoop: runLoop, stopping: stopping)
    }

    private init(thread: DataThread, runLoop: RunLoopRef, stopping: StopFlag) {
        self.thread = thread
        self.runLoop = runLoop
        stopFlag = stopping
    }

    /// Control plane. Runs `block` on the Render thread between vsync callbacks; once `stop()` began, right here.
    func perform(_ block: @escaping @Sendable () -> Void) {
        let queued = stopped.withLock { stopped in
            guard !stopped else { return false }
            CFRunLoopPerformBlock(runLoop.runLoop, CFRunLoopMode.defaultMode.rawValue, block)
            return true
        }
        guard queued else { return block() }
        CFRunLoopWakeUp(runLoop.runLoop)
    }

    /// Runs `block` on the Render thread and returns its result.
    func run<T: Sendable>(_ block: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            perform { continuation.resume(returning: block()) }
        }
    }

    var threadID: UInt64? { thread.threadID }

    func stop() async {
        stopped.withLock { stopped in
            guard !stopped else { return }
            stopped = true
            stopFlag.flag.store(true, ordering: .releasing)
            CFRunLoopPerformBlock(runLoop.runLoop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        }
        CFRunLoopWakeUp(runLoop.runLoop)
        await thread.join()
    }
}
