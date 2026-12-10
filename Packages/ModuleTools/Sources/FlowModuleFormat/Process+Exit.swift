package import Foundation

package extension Process {
    /// Runs the process, calls `whileRunning`, e.g. to read its pipes, and returns once it exited. Not `waitUntilExit()`,
    /// which on the main thread spins its run loop and returns some 65 ms after the exit.
    func runToExit(whileRunning: () -> Void = {}) throws {
        let exited = DispatchSemaphore(value: 0)
        terminationHandler = { _ in exited.signal() }
        try run()
        whileRunning()
        exited.wait()
    }
}
