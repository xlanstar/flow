@testable import FlowModuleConformance
import Darwin
import FlowModuleFormat
import Foundation
import Testing

/// The names of this checkout's scenarios, SPEC.md's or general; `scenariosDecode` reports why if there are none.
private let scenarios = (try? Scenario.all(in: Scenario.checkout)) ?? []
private let specNames = scenarios.filter { $0.scenario.spec == true }.map(\.name)
private let generalNames = scenarios.filter { $0.scenario.spec != true }.map(\.name)

/// Whether cargo is in PATH: machines without Rust skip its example.
let cargoInstalled = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
    .contains { FileManager.default.isExecutableFile(atPath: "\($0)/cargo") }

private let templateManifest: [String: any Sendable] = ["id": "com.example.mymodule", "name": "MyModule", "version": "0.1.0", "abi": 0]

/// SDK/conformance/scenarios against each language's example, as `flow-module test` runs them, each scenario a test case
/// of its own; CI runs each language's tests as a job of its own (.github/workflows/check.yml).
@MainActor
struct ConformanceTests {
    @Test func scenariosDecode() throws {
        let scenarios = try Scenario.all(in: Scenario.checkout)
        #expect(scenarios.contains { $0.scenario.spec == true })
        #expect(scenarios.contains { $0.scenario.spec != true })
    }

    /// SyntheticModule.c without nodes: the scenarios of display.node.metal4 are skipped.
    @Test(arguments: specNames) func cModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(), skipping: ["node-pass"])
    }

    @Test(arguments: generalNames) func cModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(), skipping: ["nodes"])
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
        ])
    }

    /// SDKModule.swift, with FlowModuleSDK.
    @Test(arguments: specNames) func swiftModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.sdk())
    }

    @Test(arguments: generalNames) func swiftModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.sdk(), failing: [
            "nodes": "step 2 (prepare): com.example.sdk.broken: prepare failed: broken on purpose (failed)",
        ])
    }

    /// SDK/rust/example, with the Rust SDK.
    @Test(.enabled(if: cargoInstalled), arguments: specNames) func rustModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.rust())
    }

    @Test(.enabled(if: cargoInstalled), arguments: generalNames) func rustModuleGeneral(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.rust(), failing: [
            "nodes": "step 2 (prepare): com.example.rust.broken: prepare failed: broken on purpose (failed)",
        ])
    }

    /// `flow-module init`'s C template, as any module, passes the general scenarios; it has no nodes.
    @Test(arguments: generalNames) func cTemplate(_ name: String) async throws {
        let source = try String(contentsOf: TestModule.templates.appending(path: "c/template/Sources/MyModule/MyModule.c"), encoding: .utf8)
        try await expectConformance(name, of: TestModule(source: source, manifest: templateManifest), skipping: ["nodes"])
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

    // MARK: flow-module-conformance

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
        let leftovers = {
            try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("conformance-module-") }
        }
        let before = try leftovers()
        let archives = try await [archive(of: valid), archive(of: invalid)]
        defer { archives.forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(await runConformance(["--scenario", "requires", archives[0].path]) == 0)
        #expect(await runConformance(["--scenario", "requires", archives[1].path]) == 1)
        #expect(try leftovers() == before)
    }

    // MARK: Helpers

    private func scenario(_ name: String) throws -> Scenario {
        try #require(Scenario.all(in: Scenario.checkout).first { $0.name == name }).scenario
    }

    /// `fixture` zipped as flow-module packs it, next to its bundle.
    private func archive(of fixture: TestModule) async throws -> URL {
        let archive = fixture.root.deletingLastPathComponent().appending(path: "\(UUID().uuidString).zip")
        try await TestModule.run("ditto", ["-c", "-k", "--norsrc", "--noextattr", fixture.root.path, archive.path])
        let module = archive.deletingPathExtension().appendingPathExtension("flowmodule")
        try FileManager.default.moveItem(at: archive, to: module)
        return module
    }

    /// `name` passes, fails as `failing` says, or is skipped if it is in `skipping`, which need display.node.metal4;
    /// with no Metal 4 GPU, a scenario that renders or prepares is skipped.
    private func expectConformance(_ name: String, of fixture: TestModule, skipping: Set<String> = [], failing: [String: String] = [:]) async throws {
        let outcome = try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario(name))
        let expected: Outcome = if skipping.contains(name) {
            .skipped("the module does not use display.node.metal4")
        } else if let reason = failing[name] {
            .failed(reason)
        } else {
            .passed
        }
        #expect(outcome == expected || outcome == .skipped("no Metal 4 GPU"), "\(outcome)")
    }
}
