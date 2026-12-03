import AppKit
import BenchmarkSupport
import FlowSampling
import Foundation

/// Flow.app playing a clip on screen, for an A/B of launch arguments (user defaults).
struct AppVariant {
    var name: String
    var arguments: [String]
}

struct AppResult {
    var label: String
    var flowCPU: Double = 0
    var flowMilliwatts: Double = 0
    var decoderCPU: Double = 0
    var instructionsPerSecond: Double = 0
    var flowGPU: Double = 0
    var windowServerGPU: Double = 0
    var allGPU: Double = 0
    var flowFootprintMB: Double = 0
    var status = "ok"

    static let header = [
        "case", "status", "Flow CPU %", "Flow mW", "decoder CPU %", "Flow+decoder M instr/s", "Flow GPU %", "WindowServer GPU %",
        "all GPU %", "Flow footprint MB",
    ].joined(separator: " | ")

    mutating func add(flow start: ProcessUsage?, _ end: ProcessUsage?, seconds: Double) {
        guard let start, let end else { return }
        let delta = end.delta(since: start)
        flowCPU = Double(delta.cpuTimeNanoseconds) / (seconds * 1e7)
        flowMilliwatts = Double(delta.energyNj) / (seconds * 1e6)
        instructionsPerSecond += Double(delta.instructions) / seconds
        flowFootprintMB = Double(end.physFootprint) / 1_048_576
    }

    /// Decoder service instances, sampled in the same order; skipped if one exited in between.
    mutating func add(decoders start: [ProcessUsage], _ end: [ProcessUsage], seconds: Double) {
        guard start.count == end.count else { return }
        for (first, last) in zip(start, end) {
            let delta = last.delta(since: first)
            decoderCPU += Double(delta.cpuTimeNanoseconds) / (seconds * 1e7)
            instructionsPerSecond += Double(delta.instructions) / seconds
        }
    }

    var row: String {
        [
            label, status, String(format: "%.2f", flowCPU), String(format: "%.0f", flowMilliwatts),
            String(format: "%.2f", decoderCPU), String(format: "%.1f", instructionsPerSecond / 1e6),
            String(format: "%.2f", flowGPU), String(format: "%.2f", windowServerGPU), String(format: "%.2f", allGPU),
            String(format: "%.0f", flowFootprintMB),
        ].joined(separator: " | ")
    }
}

@MainActor
enum AppRun {
    /// Opens `file` (copied alone into a fresh folder, so nothing resumes or queues) in `app` with `variant`'s
    /// arguments, places the window at 1280 × 720 pt, and measures after `warmup`.
    static func run(app: URL, file: URL, variant: AppVariant, warmup: Double, duration: Double) async -> AppResult {
        let label = "\(variant.name)-\(file.deletingPathExtension().lastPathComponent)"
        var result = AppResult(label: label)
        let folder = FileManager.default.temporaryDirectory.appending(path: "flow-compositing-\(UUID().uuidString)")
        let copy = folder.appending(path: file.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: copy)
        } catch {
            result.status = "\(error)"
            return result
        }
        guard ProcessSampler.pids(named: "Flow").isEmpty else {
            result.status = "Flow is already running"
            return result
        }
        let decoders = Set(ProcessSampler.pids(named: "VTDecoderXPCService"))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"] + variant.arguments
        let running: NSRunningApplication
        do {
            running = try await NSWorkspace.shared.open([copy], withApplicationAt: app, configuration: configuration)
        } catch {
            result.status = "\(error)"
            return result
        }
        let pid = running.processIdentifier
        defer { finish(running) }
        try? await Task.sleep(for: .seconds(1.5))
        if await !placeWindow(pid: pid) { result.status = "window not placed" }
        try? await Task.sleep(for: .seconds(max(warmup - 1.5, 0)))

        let decoderPIDs = ProcessSampler.pids(named: "VTDecoderXPCService").filter { !decoders.contains($0) }
        let startGPU = GPUSampler.clients()
        let startFlow = try? ProcessSampler.sample(pid: pid)
        let startDecoders = decoderPIDs.compactMap { try? ProcessSampler.sample(pid: $0) }
        let started = ContinuousClock.now
        try? await Task.sleep(for: .seconds(duration))
        let elapsed = ContinuousClock.now - started
        let endGPU = GPUSampler.clients()
        let endFlow = try? ProcessSampler.sample(pid: pid)
        let endDecoders = decoderPIDs.compactMap { try? ProcessSampler.sample(pid: $0) }

        let seconds = elapsed.inSeconds
        let gpu = GPUDelta(start: startGPU, end: endGPU, seconds: seconds)
        result.flowGPU = gpu.percent([pid])
        result.windowServerGPU = gpu.windowServer
        result.allGPU = gpu.all
        result.add(flow: startFlow, endFlow, seconds: seconds)
        result.add(decoders: startDecoders, endDecoders, seconds: seconds)
        if decoderPIDs.isEmpty { result.status = "no decoder; not playing" }
        return result
    }

    private static func placeWindow(pid: Int32) async -> Bool {
        // Where compete places every player.
        let script = """
        tell application "System Events" to tell (first process whose unix id is \(pid))
            set frontmost to true
            set position of front window to {0, 40}
            set size of front window to {1280, 720}
        end tell
        """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        while process.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return process.terminationStatus == 0
    }

    private static func finish(_ app: NSRunningApplication) {
        app.terminate()
        let deadline = Date().addingTimeInterval(10)
        while !app.isTerminated, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        if !app.isTerminated { app.forceTerminate() }
    }
}
