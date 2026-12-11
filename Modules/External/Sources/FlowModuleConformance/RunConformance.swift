import Darwin
import FlowModuleFormat
import Foundation

let usage = """
Usage: flow-module-conformance [--spec] [--scenarios <dir>] [--scenario <name>]... <file.flowmodule|bundle>

Runs the conformance scenarios built in (SDK/conformance/scenarios) against a module through Flow's loader, each in a
process of its own on a fresh copy of the module: those any module passes, or with --spec those of a module that
implements SDK/conformance/SPEC.md; --scenarios runs those in a directory instead, --scenario the ones named, of either.
"""

/// How flow-module-conformance runs each scenario in a process of its own: this executable, with `--child`.
struct Isolation {
    var executable: URL
    /// Past it, the scenario's process is killed and the scenario fails.
    var timeout: Duration = .seconds(60)
}

/// flow-module-conformance with `arguments`: runs SDK/conformance/scenarios, general or SPEC.md's, against a module
/// through Flow's loader, each in a process of its own with `isolation`, else in this one, and prints each outcome.
/// Returns 0 when no scenario failed, `EX_USAGE` for an invalid invocation, 1 otherwise.
@MainActor
func runConformance(_ arguments: [String], isolation: Isolation? = nil) async -> Int32 {
    let options: ConformanceOptions
    do {
        guard let parsed = try ConformanceOptions(arguments) else {
            print(usage)
            return 0
        }
        options = parsed
    } catch {
        return failure(error.message, status: EX_USAGE)
    }
    var scenarios: [(name: String, scenario: Scenario)]
    do {
        scenarios = try Scenario.all(in: options.directory)
    } catch {
        return failure("scenarios: \(error)", status: 1)
    }
    if let unknown = options.names.first(where: { name in !scenarios.contains { $0.name == name } }) {
        return failure("no scenario \(unknown)", status: EX_USAGE)
    }
    if options.names.isEmpty {
        scenarios.removeAll { ($0.scenario.spec ?? false) != options.spec }
    } else {
        scenarios.removeAll { !options.names.contains($0.name) }
    }
    if let outcomeFile = options.outcomeFile, let child = scenarios.first {
        return await Isolation.runChild(child.scenario, on: options.module, outcomeFile: outcomeFile)
    }

    let module = options.module
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: module.path, isDirectory: &isDirectory) else {
        return failure("no such file: \(module.path)", status: 1)
    }
    let bundle = isDirectory.boolValue ? module : FileManager.default.temporaryDirectory
        .appending(path: "conformance-module-\(UUID().uuidString)", directoryHint: .isDirectory)
    // Also when the module is invalid.
    defer { if bundle != module { try? FileManager.default.removeItem(at: bundle) } }
    do {
        if bundle != module { try ModuleArchive.extract(module, to: bundle) }
        try ModuleBundle(at: bundle).validate(for: .flow)
    } catch {
        return failure("\(module.lastPathComponent): \(error)", status: 1)
    }
    return await run(scenarios, on: bundle, options: options, isolation: isolation)
}

/// Runs and prints each scenario; 0 when none failed, else 1.
@MainActor
private func run(_ scenarios: [(name: String, scenario: Scenario)], on bundle: URL, options: ConformanceOptions, isolation: Isolation?) async -> Int32 {
    let outcomes = await outcomes(of: scenarios, on: bundle, directory: options.directory, isolation: isolation) { name, scenario, outcome in
        switch outcome {
        case .passed:
            print("ok    \(name)")
        case .skipped(let reason):
            print("skip  \(name): \(reason)")
        case .failed(let reason), .activationFailed(let reason):
            print("FAIL  \(name): \(scenario.summary)\n      \(reason)")
        }
    }
    let failures = outcomes.count { if case .skipped = $0 { false } else { $0 != .passed } }
    let count = scenarios.count == 1 ? "1 scenario" : "\(scenarios.count) scenarios"
    print(failures == 0 ? "\(count), none failed" : "\(count), \(failures) failed")
    return failures == 0 ? 0 : 1
}

/// Each scenario's outcome, also given to `report` in order as it comes: in a process of its own with `isolation`, all at
/// once but one that runs on the GPU at a time, else one after another in this one, from `directory`'s scenarios or the
/// built-in ones. Once activating failed, those that activate are skipped.
@MainActor
func outcomes(
    of scenarios: [(name: String, scenario: Scenario)],
    on bundle: URL,
    directory: URL? = nil,
    isolation: Isolation?,
    report: (String, Scenario, Outcome) -> Void = { _, _, _ in }
) async -> [Outcome] {
    var outcomes: [Outcome] = []
    func activationFailed() -> Bool {
        outcomes.contains { if case .activationFailed = $0 { true } else { false } }
    }
    guard let isolation else {
        for (name, scenario) in scenarios {
            let outcome = activationFailed() && scenario.activates ? .skipped("activate failed") : await ScenarioRunner(bundle: bundle).run(scenario)
            report(name, scenario, outcome)
            outcomes.append(outcome)
        }
        return outcomes
    }
    // All at once: those that activate once activating failed run for nothing, but harmlessly, in processes of their own.
    var finished: [Int: Outcome] = [:]
    func reportFinished() {
        while let outcome = finished.removeValue(forKey: outcomes.count) {
            let (name, scenario) = scenarios[outcomes.count]
            let shown = activationFailed() && scenario.activates ? .skipped("activate failed") : outcome
            report(name, scenario, shown)
            outcomes.append(shown)
        }
    }
    await runAtOnce(scenarios.map(\.scenario), limit: ProcessInfo.processInfo.activeProcessorCount) { index in
        let (name, scenario) = scenarios[index]
        return await isolation.run(name, scenario, on: bundle, scenarios: directory)
    } finish: { index, outcome in
        finished[index] = outcome
        reportFinished()
    }
    return outcomes
}

/// Runs each of `scenarios` by its index, at most `limit` and one that runs on the GPU at a time, starting them in order
/// as they can; gives `finish` each outcome as it comes.
@MainActor
func runAtOnce(
    _ scenarios: [Scenario], limit: Int, run: @escaping @Sendable (Int) async -> Outcome, finish: (Int, Outcome) -> Void
) async {
    var waiting = Array(scenarios.indices)
    var running = 0
    var gpuBusy = false
    await withTaskGroup(of: (Int, Outcome).self) { group in
        while true {
            while running < limit, let next = waiting.firstIndex(where: { !gpuBusy || !scenarios[$0].runsOnGPU }) {
                let index = waiting.remove(at: next)
                gpuBusy = gpuBusy || scenarios[index].runsOnGPU
                running += 1
                group.addTask { await (index, run(index)) }
            }
            guard let (index, outcome) = await group.next() else { return }
            running -= 1
            if scenarios[index].runsOnGPU { gpuBusy = false }
            finish(index, outcome)
        }
    }
}

extension Isolation {
    /// Metal's API and shader validation, which allocate in every call.
    static let validation = ["MTL_DEBUG_LAYER", "MTL_SHADER_VALIDATION", "MTL_SHADER_VALIDATION_REPORT_TO_STDERR", "MTL_SHADER_VALIDATION_ABORT_ON_FAULT"]

    /// In the process `run` starts: runs `scenario` on the bundle the parent checked, and writes its outcome to
    /// `outcomeFile`. Its files go next to it, in a directory the parent removes, also once this process was killed.
    @MainActor
    static func runChild(_ scenario: Scenario, on bundle: URL, outcomeFile: URL) async -> Int32 {
        let parentExit = exitWithParent()
        defer { parentExit?.cancel() }
        CrashExit.install()
        let runner = ScenarioRunner(bundle: bundle, linksDylibs: true, directory: outcomeFile.deletingLastPathComponent())
        let outcome = await runner.run(scenario)
        return (try? JSONEncoder().encode(outcome).write(to: outcomeFile)) == nil ? 1 : 0
    }

    /// Ends this process once the parent's ended: an orphan would hold the parent's stdout, which whoever ran the parent
    /// reads to its end.
    private static func exitWithParent() -> (any DispatchSourceProcess)? {
        let parent = getppid()
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        source.setEventHandler { _exit(1) }
        source.activate()
        // Orphans become launchd's.
        guard parent != 1, getppid() == parent else { _exit(1) }
        return source
    }

    /// Runs `scenario` in a process of its own. One that encodes runs with Metal's validation, then, once that passed,
    /// for `encode` without it to count allocations: one after the other, as each holds Metal's memory
    /// (`Scenario.runsOnGPU`).
    @MainActor
    func run(_ name: String, _ scenario: Scenario, on bundle: URL, scenarios: URL?) async -> Outcome {
        let countsAllocations = scenario.steps.contains { $0.do == .encode }
        guard countsAllocations || scenario.steps.contains(where: { $0.do == .encodeFrameNodes }) else {
            return await run(name, on: bundle, scenarios: scenarios, validated: nil)
        }
        let validated = await run(name, on: bundle, scenarios: scenarios, validated: true)
        guard countsAllocations, validated == .passed else { return validated }
        return await run(name, on: bundle, scenarios: scenarios, validated: false)
    }

    /// `validated`: with Metal's validation, without it, or as this process runs if `nil`.
    @MainActor
    private func run(_ name: String, on bundle: URL, scenarios: URL?, validated: Bool?) async -> Outcome {
        let work = FileManager.default.temporaryDirectory.appending(path: "conformance-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: work) }
        let outcomeFile = work.appending(path: "outcome.json")
        let process = Process()
        process.executableURL = executable
        process.arguments = (scenarios.map { ["--scenarios", $0.path] } ?? []) + ["--scenario", name, "--child", outcomeFile.path, bundle.path]
        var environment = ProcessInfo.processInfo.environment
        for key in Self.validation {
            environment[key] = validated == true ? "1" : validated == false ? nil : environment[key]
        }
        process.environment = environment
        let (exit, exited) = AsyncStream.makeStream(of: Never.self)
        let ended = DispatchSemaphore(value: 0)
        // Signalled first: once `exit` ends, `ended` tells whether the process did.
        process.terminationHandler = { _ in
            ended.signal()
            exited.finish()
        }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try process.run()
        } catch {
            return .failed("cannot run \(executable.path): \(error.localizedDescription)")
        }
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in exit {}
                return false
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return true
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        // Cancelling this task ends both waits at once, the process still running.
        if Self.killIfRunning(process, ended: ended) {
            return .failed(timedOut && !Task.isCancelled ? "timed out after \(timeout.components.seconds) s" : "cancelled")
        }
        let shown = validated == true ? " with Metal's validation" : ""
        if let data = try? Data(contentsOf: outcomeFile), let outcome = try? JSONDecoder().decode(Outcome.self, from: data) { return outcome }
        let status = process.terminationStatus
        // `CrashExit` exits with 128 and the signal.
        if process.terminationReason == .uncaughtSignal || status > 128 { return .failed("crashed\(shown): signal \(status > 128 ? status - 128 : status)") }
        return .failed("exited\(shown) with \(status) before it ended")
    }

    /// Kills `process` unless its termination handler signalled `ended`, and returns once it has; whether it was still
    /// running. Not `waitUntilExit()`, which on the main actor runs its run loop, and other work there, until well after.
    private static func killIfRunning(_ process: Process, ended: DispatchSemaphore) -> Bool {
        guard ended.wait(timeout: .now()) == .timedOut else { return false }
        kill(process.processIdentifier, SIGKILL)
        ended.wait()
        return true
    }
}

/// The command line of flow-module-conformance.
private struct ConformanceOptions {
    /// The scenarios built in if `nil`.
    var directory: URL?
    var spec = false
    var names: [String] = []
    var module: URL
    /// `--child <file>`: runs the one scenario named in this process on a bundle the parent checked, and writes its
    /// outcome there as JSON instead of printing it, its other files in that file's directory (`Isolation`).
    var outcomeFile: URL?

    /// `nil` for `--help`.
    init?(_ arguments: [String]) throws(ConformanceUsageError) {
        var arguments = arguments[...]
        var module: URL?
        while let argument = arguments.popFirst() {
            switch argument {
            case "-h", "--help":
                return nil
            case "--spec":
                spec = true
            case "--scenarios", "--scenario", "--child":
                guard let value = arguments.popFirst() else { throw ConformanceUsageError("\(argument) needs a value") }
                switch argument {
                case "--scenarios": directory = URL(filePath: value, directoryHint: .isDirectory)
                case "--scenario": names.append(value)
                default: outcomeFile = URL(filePath: value)
                }
            default:
                guard module == nil, !argument.hasPrefix("-") else { throw ConformanceUsageError("unexpected argument: \(argument)") }
                module = URL(filePath: argument)
            }
        }
        guard let module else { throw ConformanceUsageError("give a module") }
        guard outcomeFile == nil || names.count == 1 else { throw ConformanceUsageError("--child takes one --scenario") }
        self.module = module
    }
}

private struct ConformanceUsageError: Error {
    let message: String

    init(_ reason: String) {
        message = "\(reason)\n\n\(usage)"
    }
}

private func failure(_ message: String, status: Int32) -> Int32 {
    FileHandle.standardError.write(Data("flow-module-conformance: \(message)\n".utf8))
    return status
}
