import BenchmarkSupport
import Darwin
import Foundation
import Synchronization

/// Flow's control signposts, `Render`, and `Present`, from `log stream`: another process's signposts cannot be read
/// in process.
final class SignpostStream: Sendable {
    struct Event: Decodable {
        var signpostName: String
        var signpostType: String
        var processID: Int32
        /// `mach_continuous_time`.
        var machTimestamp: UInt64
    }

    private struct State {
        var started = false
        var pending = Data()
        var events: [Event] = []
    }

    private let process: Process
    private let state = Mutex(State())

    private init(process: Process) {
        self.process = process
    }

    /// Starts `log stream` and waits until it filters, so no event after this returns is missed.
    static func start() async throws -> SignpostStream {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = [
            "stream", "--signpost", "--style", "ndjson", "--predicate",
            #"subsystem == "Flow" AND (category == "PointsOfInterest" OR signpostName IN {"Render", "Present"})"#,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let stream = SignpostStream(process: process)
        pipe.fileHandleForReading.readabilityHandler = { [stream] handle in
            stream.receive(handle.availableData)
        }
        try process.run()

        let deadline = ContinuousClock.now + .seconds(10)
        while !stream.state.withLock({ $0.started }) {
            guard process.isRunning, ContinuousClock.now < deadline else {
                stream.stop()
                throw BenchmarkFailure("log stream did not start")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return stream
    }

    /// Events of `pid` so far, in order.
    func events(of pid: Int32) -> [Event] {
        state.withLock { $0.events.filter { $0.processID == pid } }
    }

    func stop() {
        (process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }

    // One JSON object per line, after a `Filtering the log data …` header once filtering starts.
    private func receive(_ data: Data) {
        state.withLock { state in
            state.pending.append(data)
            while let newline = state.pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = state.pending[state.pending.startIndex..<newline]
                state.pending.removeSubrange(...newline)
                if let event = try? JSONDecoder().decode(Event.self, from: line) {
                    state.events.append(event)
                } else if line.starts(with: Data("Filtering".utf8)) {
                    state.started = true
                }
            }
        }
    }
}
