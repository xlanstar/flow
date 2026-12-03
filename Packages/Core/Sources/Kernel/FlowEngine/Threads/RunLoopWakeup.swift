import CoreFoundation

/// Wakes the Render thread's run loop from another thread to call `RenderLoop.overlaysDidChange()`; neither locks in
/// Flow code nor allocates.
///
/// The source retains the loop, so a signal racing `invalidate()` never reaches a released loop; `RenderLoop.detach()`
/// drops its reference to break the cycle.
// @unchecked Sendable: CFRunLoopSourceSignal and CFRunLoopWakeUp are thread-safe; `invalidate` runs on the Render thread.
final class RunLoopWakeup: @unchecked Sendable {
    private let source: CFRunLoopSource
    private let runLoop: CFRunLoop

    /// Render thread. Calls `loop.overlaysDidChange()` on this thread's run loop until `invalidate()`.
    init(loop: RenderLoop) {
        var context = CFRunLoopSourceContext()
        context.info = Unmanaged.passUnretained(loop).toOpaque()
        context.retain = { info in
            guard let info else { return nil }
            return UnsafeRawPointer(Unmanaged<RenderLoop>.fromOpaque(info).retain().toOpaque())
        }
        context.release = { info in
            guard let info else { return }
            Unmanaged<RenderLoop>.fromOpaque(info).release()
        }
        context.perform = { info in
            guard let info else { return }
            Unmanaged<RenderLoop>.fromOpaque(info).takeUnretainedValue().overlaysDidChange()
        }
        source = CFRunLoopSourceCreate(nil, 0, &context)
        // swiftlint:disable:next force_unwrapping - Imported as IUO; never nil on a running thread.
        runLoop = CFRunLoopGetCurrent()!
        CFRunLoopAddSource(runLoop, source, .defaultMode)
    }

    func signal() {
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(runLoop)
    }

    /// Render thread, from `RenderLoop.detach()`; later signals do nothing.
    func invalidate() {
        CFRunLoopSourceInvalidate(source)
    }
}
