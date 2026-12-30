@testable import FlowModuleConformance
import Darwin
import FlowModuleFormat
import Foundation
import Synchronization
import Testing

/// The names of the built-in scenarios, SPEC.md's or general; `scenariosDecode` reports why if there are none.
private let scenarios = (try? Scenario.all()) ?? []
private let specNames = scenarios.filter { $0.scenario.spec == true }.map(\.name)
private let generalNames = scenarios.filter { $0.scenario.spec != true }.map(\.name)

/// Whether cargo is in PATH: machines without Rust skip its example.
let cargoInstalled = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    .contains { FileManager.default.isExecutableFile(atPath: "\($0)/cargo") }

/// The flow-module-conformance built with this test bundle.
private let conformanceRunner = Optional(Bundle(for: TestModule.self))
    .map { $0.bundleURL.deletingLastPathComponent().appending(path: "flow-module-conformance") }
    .flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }

private let templateManifest: [String: any Sendable] = ["id": "com.example.mymodule", "name": "MyModule", "version": "0.1.0", "abi": 0]

/// SDK/conformance/scenarios against each language's example, as `flow-module test` runs them, each scenario a test case
/// of its own; CI runs each language's tests as a job of its own (.github/workflows/check.yml).
@MainActor
struct ConformanceTests {
    /// Built in, as in this checkout's SDK/conformance/scenarios.
    @Test func scenariosDecode() throws {
        let scenarios = try Scenario.all()
        #expect(scenarios.contains { $0.scenario.spec == true })
        #expect(scenarios.contains { $0.scenario.spec != true })
        let checkout = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../SDK/conformance/scenarios")
        #expect(try Scenario.all(in: checkout).map(\.name) == scenarios.map(\.name))
    }

    /// SyntheticModule.c without nodes: the scenarios of nodes and node types are skipped.
    @Test(arguments: specNames) func cModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(), skipping: [
            "node-pass", "node-type", "frame-node", "frame-node-incompatible", "frame-window", "frame-window-incompatible",
        ])
    }

    @Test(arguments: generalNames) func cModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(), skipping: ["nodes", "encode", "frame-encode"])
    }

    /// SyntheticModule.c with SyntheticNode.m's nodes.
    @Test(arguments: specNames) func objectiveCModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(defines: ["TEST_NODE"]))
    }

    /// SPEC.md's `broken` node fails to prepare, and SyntheticNode.m registers nodes Flow refuses, as no module should.
    @Test(arguments: generalNames) func objectiveCModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(defines: ["TEST_NODE"]), failing: [
            "activate": #"""
            step 1 (activate): Flow refused com.example.synthetic.unknown-runtime: runtime x-example is unknown; \#
            com.example.synthetic.bad-descriptor: descriptor: unknown hook nowhere, expected none
            """#,
            "nodes": "step 2 (prepare): com.example.synthetic.broken: prepare failed: broken on purpose (failed)",
            "encode": "step 2 (encode): com.example.synthetic.broken: prepare failed: broken on purpose (failed)",
        ])
    }

    /// SDKModule.swift, with FlowModuleSDK.
    @Test(arguments: specNames) func swiftModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.sdk())
    }

    @Test(arguments: generalNames) func swiftModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.sdk(), failing: [
            "nodes": "step 2 (prepare): com.example.sdk.broken: prepare failed: broken on purpose (failed)",
            "encode": "step 2 (encode): com.example.sdk.broken: prepare failed: broken on purpose (failed)",
        ])
    }

    /// SDK/rust/example, with the Rust SDK.
    @Test(.enabled(if: cargoInstalled), arguments: specNames) func rustModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.rust())
    }

    @Test(.enabled(if: cargoInstalled), arguments: generalNames) func rustModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.rust(), failing: [
            "nodes": "step 2 (prepare): com.example.rust.broken: prepare failed: broken on purpose (failed)",
            "encode": "step 2 (encode): com.example.rust.broken: prepare failed: broken on purpose (failed)",
        ])
    }

    /// `flow-module init`'s C template, as any module, passes the general scenarios; it has no nodes.
    @Test(arguments: generalNames) func cTemplate(_ name: String) async throws {
        let source = try String(contentsOf: TestModule.templates.appending(path: "c/template/Sources/MyModule/MyModule.c"), encoding: .utf8)
        try await expectConformance(name, of: TestModule(source: source, manifest: templateManifest), skipping: ["nodes", "encode", "frame-encode"])
    }

    /// `flow-module init`'s Swift template, which uses every capability.
    @Test(arguments: generalNames) func swiftTemplate(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.swiftTemplate(manifest: templateManifest))
    }

    /// Components with ids under another module's id are refused.
    @Test func refusedRegistrationsFailActivate() async throws {
        let fixture = try await TestModule(manifest: TestModule.manifest.merging(["id": "com.example.other"]) { $1 })
        let outcome = try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario("activate"))
        guard case .failed(let reason) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        let source = "com.example.synthetic.source"
        #expect(reason.hasPrefix(
            #"step 1 (activate): Flow refused \#(source): component id "\#(source)" must start with "com.example.other." (the manifest's id and a dot); "#
        ))
    }

    /// A module that keeps a FlowRef of its own is never destroyed.
    @Test func leakedReferenceFailsRetire() async throws {
        let fixture = try await TestModule(defines: ["TEST_LEAK_REF"])
        let outcome = try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario("retire"))
        #expect(outcome == .failed(
            "step 3 (retire): FlowModule.destroy did not run once Flow let go of everything: the module still holds a FlowRef it made"
        ))
    }

    /// A second `retire` reports the module retired rather than reading what Flow let go of.
    @Test func retiringTwiceFails() async throws {
        let fixture = try await TestModule()
        var twice = try scenario("retire")
        twice.steps = Array(twice.steps.prefix(3)) + [ScenarioStep(do: .retire)]
        #expect(await ScenarioRunner(bundle: fixture.bundle.url).run(twice) == .failed("step 4 (retire): already retired"))
    }

    /// An activation that throws fails its scenario as such, and later scenarios that activate are skipped; in this
    /// process, or each in a process of its own, all at once, reported in order.
    @Test(arguments: conformanceRunner == nil ? [false] : [false, true]) func skipsWhatActivatesOnceActivatingFailed(isolated: Bool) async throws {
        let fixture = try await TestModule(defines: ["TEST_ACTIVATE_FAILS"])
        var reported: [String] = []
        let outcomes = try await outcomes(
            of: Scenario.all().filter { ["activate", "destroy", "requires"].contains($0.name) },
            on: fixture.bundle.url,
            isolation: isolated ? isolation() : nil
        ) { name, _, _ in reported.append(name) }
        #expect(reported == ["activate", "destroy", "requires"])
        #expect(outcomes == [
            .activationFailed(#"step 1 (activate): failed with "activation failed on purpose (failed)", expected nothing"#),
            .skipped("activate failed"),
            .passed,
        ])
    }

    /// Encodes a frame of each node through Flow's adapter, with Metal's validation, then without it to count
    /// allocations: the run is the runner's, so the validation scripts/test.sh turns on does not hide them. Metal's
    /// allocation at an encoder's first barrier is not the node's. `frame-encode` runs each Frame Graph type's nodes in
    /// Flow's segment, with the validation only; also one Flow gives only outputs between two frames.
    @Test(.requiresMetal4, .enabled(if: conformanceRunner != nil), arguments: [
        ("encode", ["TEST_INVERT_ONLY"], nil),
        ("encode", ["TEST_INVERT_ONLY", "TEST_INVERT_BARRIERS"], nil),
        ("encode", ["TEST_INVERT_ONLY", "TEST_INVERT_SKIPS_OUTPUT"], "step 2 (encode): com.example.synthetic.invert: encode did not write all of pass.output"),
        ("encode", ["TEST_INVERT_ONLY", "TEST_INVERT_ALLOCATES"], "step 2 (encode): com.example.synthetic.invert: encode allocated"),
        ("frame-encode", [], nil),
        ("frame-encode", ["TEST_FRAME_INVERT_FAILS"], "step 2 (encodeFrameNodes): com.example.synthetic.frame-inversion: prepare failed: frame-invert"),
        ("frame-encode", ["TEST_FRAME_BLEND_TRAPS"], "crashed with Metal's validation: signal 6"),
    ])
    func encodesEachNode(scenario name: String, defines: [String], failure: String?) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"] + defines)
        let outcome = try await isolation().run(name, scenario(name), on: fixture.bundle.url, scenarios: nil)
        if let failure, case .failed(let reason) = outcome {
            #expect(reason.hasPrefix(failure), "\(reason)")
        } else {
            #expect(failure == nil && outcome == .passed, "\(outcome)")
        }
    }

    /// A scenario's crash or hang fails only that scenario.
    @Test(.enabled(if: conformanceRunner != nil), arguments: [("TEST_ACTIVATE_CRASHES", "crashed: signal 5"), ("TEST_ACTIVATE_HANGS", "timed out after 2 s")])
    func isolatesEachScenario(define: String, failure: String) async throws {
        let fixture = try await TestModule(defines: [define])
        let outcome = try await isolation(timeout: .seconds(2)).run("activate", scenario("activate"), on: fixture.bundle.url, scenarios: nil)
        #expect(outcome == .failed(failure))
    }

    /// Once the validated encode failed, the one counting allocations, which would hang, does not run.
    @Test(.requiresMetal4, .enabled(if: conformanceRunner != nil)) func skipsTheCountedEncodeOnceTheValidatedOneFailed() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE", "TEST_INVERT_ONLY", "TEST_INVERT_SKIPS_OUTPUT", "TEST_INVERT_HANGS_UNVALIDATED"])
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = try await isolation(timeout: .seconds(30)).run("encode", scenario("encode"), on: fixture.bundle.url, scenarios: nil)
        #expect(clock.now - start < .seconds(30))
        guard case .failed(let reason) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(reason.hasPrefix("step 2 (encode): com.example.synthetic.invert: encode did not write all of pass.output"))
    }

    /// Scenarios run at once, at most `limit`, but one that runs on the GPU at a time, each process holding Metal's memory.
    @Test(arguments: [2, 100]) func runsOneGPUScenarioAtATime(limit: Int) async throws {
        struct Running {
            var now = 0
            var gpu = 0
            var most = 0
            var mostOnGPU = 0
        }
        let scenarios = try Scenario.all().map(\.scenario)
        try #require(scenarios.count { $0.runsOnGPU } > 1)
        let running = Mutex(Running())
        var finished: [Int] = []
        await runAtOnce(scenarios, limit: limit) { index in
            let onGPU = scenarios[index].runsOnGPU
            running.withLock {
                $0.now += 1
                $0.gpu += onGPU ? 1 : 0
                $0.most = max($0.most, $0.now)
                $0.mostOnGPU = max($0.mostOnGPU, $0.gpu)
            }
            try? await Task.sleep(for: .milliseconds(20))
            running.withLock {
                $0.now -= 1
                $0.gpu -= onGPU ? 1 : 0
            }
            return .passed
        } finish: { index, _ in
            finished.append(index)
        }
        #expect(finished.sorted() == Array(scenarios.indices))
        let most = running.withLock { $0 }
        #expect((2...limit).contains(most.most))
        #expect(most.mostOnGPU == 1)
    }

    /// Activated again, a module writes into the storage directory it was given first, as in Flow.
    @Test func reactivatedModuleWritesIntoItsStorage() async throws {
        let fixture = try await TestModule(defines: ["TEST_WRITES_STORAGE"])
        #expect(try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario("activate")) == .passed)
    }

    /// A scenario's process that ends on its own removes its module copy, and at exit the storage Flow's host still holds.
    @Test(.enabled(if: conformanceRunner != nil)) func scenarioProcessRemovesItsFilesAtExit() async throws {
        let fixture = try await TestModule(defines: ["TEST_WRITES_STORAGE"])
        let work = FileManager.default.temporaryDirectory.appending(path: "conformance-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let outcomeFile = work.appending(path: "outcome.json")
        try await TestModule.run(
            #require(conformanceRunner),
            ["--scenario", "activate", "--child", outcomeFile.path, fixture.bundle.url.path]
        )
        #expect(try JSONDecoder().decode(Outcome.self, from: Data(contentsOf: outcomeFile)) == .passed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: work.path) == ["outcome.json"])
    }

    /// A scenario's process ends with the runner's rather than holding its output as an orphan.
    @Test(.enabled(if: conformanceRunner != nil)) func scenarioProcessEndsWithTheRunner() async throws {
        let fixture = try await TestModule(defines: ["TEST_ACTIVATE_HANGS"])
        let work = FileManager.default.temporaryDirectory.appending(path: "conformance-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let outcomeFile = work.appending(path: "outcome.json")
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        // The shell, the scenario process's parent, exits at once.
        shell.arguments = try [
            "-c", #""$0" --scenario activate --child "$1" "$2" > /dev/null 2>&1 & echo $!"#,
            #require(conformanceRunner).path, outcomeFile.path, fixture.bundle.url.path,
        ]
        let child = try await #require(pid_t(printed(by: shell).trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = ContinuousClock.now + .seconds(10)
        while kill(child, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let ended = kill(child, 0) != 0
        #expect(ended)
        if !ended { kill(child, SIGKILL) }
    }

    /// Cancelled, a scenario's run kills its process, still running, waits for it to end, and removes the files it left:
    /// its module copy and storage, made before the activation hung.
    @Test(.enabled(if: conformanceRunner != nil)) func cancellingEndsTheScenarioProcess() async throws {
        let fixture = try await TestModule(defines: ["TEST_ACTIVATE_HANGS"])
        let (isolation, activate) = try (isolation(), scenario("activate"))
        let run = Task { await isolation.run("activate", activate, on: fixture.bundle.url, scenarios: nil) }
        // The scenario's process is the one with the fixture's path among its arguments, after `--child <file>`.
        var child: (pid: pid_t, work: URL)?
        var left: [String] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while !left.contains(where: { $0.hasPrefix("FlowModuleStorage-") }), ContinuousClock.now < deadline {
            let pgrep = Process()
            pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
            pgrep.arguments = ["-lf", fixture.bundle.url.path]
            let line = try await printed(by: pgrep).split(separator: "\n").first ?? ""
            if let pid = pid_t(line.prefix { $0 != " " }), let file = line.firstMatch(of: /--child (\S+)/)?.1 {
                child = (pid, URL(filePath: String(file)).deletingLastPathComponent())
            }
            left = child.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.work.path) } ?? []
            try await Task.sleep(for: .milliseconds(20))
        }
        run.cancel()
        #expect(await run.value == .failed("cancelled"))
        let (pid, work) = try #require(child)
        let ended = kill(pid, 0) != 0
        #expect(ended)
        if !ended { kill(pid, SIGKILL) }
        #expect(left.contains { $0.hasPrefix("conformance-") && $0.hasSuffix(".flowmodule") }, "\(left)")
        #expect(!FileManager.default.fileExists(atPath: work.path))
    }

    /// With the scenarios built in, a copy outside the checkout runs them; also nodes, as the tool is one file without the
    /// resource bundle of Flow's Metal module.
    @Test(.enabled(if: conformanceRunner != nil), arguments: [
        ("activate", [String]()), ("requires", []), ("nodes", ["TEST_NODE", "TEST_NO_BROKEN"]), ("encode", ["TEST_NODE", "TEST_NO_BROKEN"]),
        ("frame-encode", ["TEST_NODE"]),
    ])
    func runsOutsideTheCheckout(scenario name: String, defines: [String]) async throws {
        let fixture = try await TestModule(defines: defines)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appending(path: "flow-module-conformance")
        try FileManager.default.copyItem(at: #require(conformanceRunner), to: copy)
        let outcome = try await Isolation(executable: copy).run(name, scenario(name), on: fixture.bundle.url, scenarios: nil)
        #expect(outcome == .passed || outcome == .skipped("no Metal 4 GPU"), "\(outcome)")
    }

    // MARK: Helpers

    private func scenario(_ name: String) throws -> Scenario {
        try #require(Scenario.all().first { $0.name == name }).scenario
    }

    /// What `process` prints on stdout, once it ended.
    private func printed(by process: Process) async throws -> String {
        let output = Pipe()
        process.standardOutput = output
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func isolation(timeout: Duration = .seconds(60)) throws -> Isolation {
        try Isolation(executable: #require(conformanceRunner), timeout: timeout)
    }

    /// `fixture` zipped as flow-module packs it, next to its bundle.
    private func archive(of fixture: TestModule) async throws -> URL {
        let archive = fixture.root.deletingLastPathComponent().appending(path: "\(UUID().uuidString).zip")
        try await TestModule.run("ditto", ["-c", "-k", "--norsrc", "--noextattr", fixture.root.path, archive.path])
        let module = archive.deletingPathExtension().appendingPathExtension("flowmodule")
        try FileManager.default.moveItem(at: archive, to: module)
        return module
    }

    /// `name` passes, fails as `failing` says, or is skipped if it is in `skipping`, for the capabilities it uses;
    /// with no Metal 4 GPU, a scenario that renders or prepares is skipped.
    private func expectConformance(_ name: String, of fixture: TestModule, skipping: Set<String> = [], failing: [String: String] = [:]) async throws {
        let outcome = try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario(name))
        let expected: Outcome = if skipping.contains(name) {
            try .skipped("the module does not use \(scenario(name).uses?.joined(separator: ", ") ?? "")")
        } else if let reason = failing[name] {
            .failed(reason)
        } else {
            .passed
        }
        #expect(outcome == expected || outcome == .skipped("no Metal 4 GPU"), "\(outcome)")
    }
}

/// The command line of flow-module-conformance.
extension ConformanceTests {
    @Test(arguments: [
        [],
        ["--scenario"],
        ["--bogus", "a.flowmodule"],
        ["a.flowmodule", "b.flowmodule"],
        ["--scenario", "nope", "a.flowmodule"],
    ])
    func refusesInvalidInvocations(_ arguments: [String]) async {
        #expect(await runConformance(arguments) == EX_USAGE)
    }

    @Test func failsWithoutTheModule() async {
        #expect(await runConformance(["/nonexistent/a.flowmodule"]) == 1)
    }

    /// Without `--spec`, the general scenarios only, which SyntheticNode.m's refused registrations fail; with it, SPEC.md's.
    /// On the bundle, not an archive, which `runsAFlowmoduleFile` would see extracted.
    @Test func runsTheGeneralOrTheSpecScenarios() async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"])
        #expect(await runConformance([fixture.bundle.url.path]) == 1)
        #expect(await runConformance(["--spec", fixture.bundle.url.path]) == 0)
    }

    /// A `.flowmodule` file is extracted for the run and removed afterwards, also when it is invalid.
    @Test func runsAFlowmoduleFile() async throws {
        let valid = try await TestModule()
        let invalid = try await TestModule(manifest: TestModule.manifest.merging(["requires": ["x-missing"]]) { $1 }, validated: false)
        let before = try await extractedModules()
        let archives = try await [archive(of: valid), archive(of: invalid)]
        defer { archives.forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(await runConformance(["--scenario", "requires", archives[0].path]) == 0)
        #expect(await runConformance(["--scenario", "requires", archives[1].path]) == 1)
        #expect(try await extractedModules() == before)
    }

    /// The runner's extracted modules in the temporary directory, listed off the main actor: the directory may hold many
    /// thousands of files.
    @concurrent
    private nonisolated func extractedModules() async throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("conformance-module-") }
    }
}
