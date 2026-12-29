@testable import FlowEngine
import Dispatch
import FlowMedia
import FlowModuleAPI
import Synchronization
import Testing

/// Records lifecycle calls; `start` blocks until `release` while `gated`, like a Bluetooth device.
private final class GatedOutput: AudioOutput, Sendable {
    enum Call: Equatable { case start, stop, updateFormat }

    let calls = Mutex<[Call]>([])
    let gated = Atomic<Bool>(false)
    let failing = Atomic<Bool>(false)
    let release = DispatchSemaphore(value: 0)
    let rate = Atomic<UInt64>(1.0.bitPattern)

    var format: PCMFormat { PCMFormat(sampleRate: 48_000, channelCount: 2) }

    func updateFormat() -> PCMFormat {
        calls.withLock { $0.append(.updateFormat) }
        return format
    }

    func start() throws {
        calls.withLock { $0.append(.start) }
        if gated.load(ordering: .acquiring) { release.wait() }
        if failing.load(ordering: .acquiring) { throw Failure() }
    }

    func stop() { calls.withLock { $0.append(.stop) } }
    func flush() {}
    func setRate(_ rate: Double) { self.rate.store(rate.bitPattern, ordering: .relaxed) }

    struct Failure: Error {}
}

/// docs/architecture/engine.md#thread-model: the control plane never waits for the device.
struct AudioOutputControlTests {
    private func calls(_ output: GatedOutput) -> [GatedOutput.Call] { output.calls.withLock { $0 } }

    @Test func requestsReturnWhileStartBlocks() async throws {
        let output = GatedOutput()
        output.gated.store(true, ordering: .releasing)
        let control = AudioOutputControl(output: output)
        control.setRunning(true)
        try await eventually { calls(output) == [.start] }

        // Start is blocked: these return at once, and parameters reach the output directly.
        control.setRunning(false)
        control.setRunning(true)
        control.setRunning(false)
        control.output.setRate(2)
        #expect(Double(bitPattern: output.rate.load(ordering: .relaxed)) == 2)

        output.release.signal()
        await control.settle()
        // The presses during the start collapse into one stop.
        #expect(calls(output) == [.start, .stop])
    }

    @Test func aFailedStartWaitsForTheNextRequest() async {
        let output = GatedOutput()
        output.failing.store(true, ordering: .releasing)
        let control = AudioOutputControl(output: output)
        control.setRunning(true)
        await control.settle()
        #expect(calls(output) == [.start], "No retry loop")

        output.failing.store(false, ordering: .releasing)
        control.setRunning(true)
        await control.settle()
        #expect(calls(output) == [.start, .start])
        control.setRunning(false)
        await control.settle()
        #expect(calls(output) == [.start, .start, .stop])
    }

    @Test func suspendHoldsTheOutputStopped() async {
        let output = GatedOutput()
        let control = AudioOutputControl(output: output)
        control.setRunning(true)
        await control.settle()
        let (format, _) = await control.suspend { $0.updateFormat() }
        #expect(format == output.format)
        #expect(calls(output) == [.start, .stop, .updateFormat])

        // A play meanwhile does not start it.
        control.setRunning(true)
        await control.settle()
        #expect(calls(output) == [.start, .stop, .updateFormat])

        control.resume()
        await control.settle()
        #expect(calls(output) == [.start, .stop, .updateFormat, .start])
    }
}
