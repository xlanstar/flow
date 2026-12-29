import Darwin
import Synchronization

/// A one-shot event a thread can `poll` for together with sockets: once `fire()`d, `descriptor` stays readable.
/// `SMBSource.cancel()` fires one to end any wait on the network (docs/architecture/engine.md#interruption).
final class PollLatch: Sendable {
    /// The pipe's read end, readable once fired.
    let descriptor: Int32
    private let writeEnd: Int32
    private let fired = Atomic<Bool>(false)

    init() throws(SMBSourceError) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw .failed(POSIXErrorCode(rawValue: errno) ?? .EMFILE, "pipe failed") }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        descriptor = ends[0]
        writeEnd = ends[1]
    }

    deinit {
        close(descriptor)
        close(writeEnd)
    }

    var isFired: Bool { fired.load(ordering: .acquiring) }

    /// Any thread; idempotent.
    func fire() {
        guard !fired.exchange(true, ordering: .acquiringAndReleasing) else { return }
        var byte: UInt8 = 1
        _ = write(writeEnd, &byte, 1)
    }

    /// Sleeps until fired or `seconds` pass; returns `isFired`.
    @discardableResult
    func wait(seconds: Double) -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !isFired {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { break }
            var descriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            _ = poll(&descriptor, 1, Self.milliseconds(left))
        }
        return isFired
    }

    /// `duration` for `poll`, rounded up so a wait never ends just short of a deadline.
    static func milliseconds(_ duration: Duration) -> Int32 {
        let (seconds, attoseconds) = duration.components
        let milliseconds = seconds * 1000 + (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: max(milliseconds, 0))
    }
}
