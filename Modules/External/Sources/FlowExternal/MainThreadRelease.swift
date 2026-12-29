import CoreFoundation
import Synchronization

/// Releases objects on the main thread, whichever thread lets go of them: the Render thread may drop the last reference
/// to a module's display node, but must neither run the module's `destroy` nor use GCD
/// (docs/architecture/engine.md#thread-classes). `push` allocates nothing and takes no lock in Flow code: a lock-free stack,
/// which a run loop source on the main thread empties. Never freed, like the `NativeHost` that holds it.
// @unchecked Sendable: `stack` is atomic, and CFRunLoopSourceSignal and CFRunLoopWakeUp are thread-safe.
final class MainThreadRelease: @unchecked Sendable {
    /// An object to release, wrapped on the main thread ahead of time; pushed once.
    // @unchecked Sendable: `next` is written only by the one `push`, before the stack publishes it, and `object` only
    // by the drain after it.
    final class Entry: @unchecked Sendable {
        /// Cleared by the drain: the pusher may still hold the entry, e.g. while its `deinit` finishes, and its last
        /// release must not take the object with it off the main thread.
        fileprivate var object: AnyObject?
        fileprivate var next: UnsafeMutableRawPointer?

        init(_ object: AnyObject) {
            self.object = object
        }
    }

    private let stack: Stack
    private let source: CFRunLoopSource
    private let mainLoop: CFRunLoop

    init() {
        let stack = Stack()
        var context = CFRunLoopSourceContext()
        context.info = Unmanaged.passUnretained(stack).toOpaque()
        context.retain = { info in
            guard let info else { return nil }
            return UnsafeRawPointer(Unmanaged<Stack>.fromOpaque(info).retain().toOpaque())
        }
        context.release = { info in
            guard let info else { return }
            Unmanaged<Stack>.fromOpaque(info).release()
        }
        context.perform = { info in
            guard let info else { return }
            Unmanaged<Stack>.fromOpaque(info).takeUnretainedValue().drain()
        }
        // swiftlint:disable:next force_unwrapping - Fails only when out of memory.
        source = CFRunLoopSourceCreate(nil, 0, &context)!
        mainLoop = CFRunLoopGetMain()
        self.stack = stack
        CFRunLoopAddSource(mainLoop, source, .commonModes)
    }

    /// Any thread: releases `entry`, and with it its object, on the main thread soon.
    func push(_ entry: Entry) {
        stack.push(entry)
        CFRunLoopSourceSignal(source)
        CFRunLoopWakeUp(mainLoop)
    }

    // @unchecked Sendable: `head` is atomic; the entries it points to are only reached through it.
    private final class Stack: @unchecked Sendable {
        /// The latest `Entry`, retained; each holds the one pushed before it.
        private let head = Atomic<UnsafeMutableRawPointer?>(nil)

        func push(_ entry: Entry) {
            let pointer = Unmanaged.passRetained(entry).toOpaque()
            var current = head.load(ordering: .relaxed)
            while true {
                entry.next = current
                let (exchanged, original) = head.compareExchange(
                    expected: current, desired: pointer, successOrdering: .releasing, failureOrdering: .relaxed
                )
                if exchanged { return }
                current = original
            }
        }

        /// Takes every entry at once, so a push meanwhile only starts a new stack: no ABA.
        func drain() {
            var next = head.exchange(nil, ordering: .acquiring)
            while let pointer = next {
                let entry = Unmanaged<Entry>.fromOpaque(pointer).takeRetainedValue()
                next = entry.next
                entry.object = nil
            }
        }
    }
}
