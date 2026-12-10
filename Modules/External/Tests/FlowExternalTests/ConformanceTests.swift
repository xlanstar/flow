@testable import FlowModuleConformance
import Darwin
import FlowModuleFormat
import Foundation
import Testing

/// The names of this checkout's scenarios; `scenariosDecode` reports why if there are none.
private let scenarioNames = (try? Scenario.all(in: Scenario.checkout).map(\.name)) ?? []

/// SDK/conformance/scenarios against each language's example, as `flow-module test` runs them, each scenario a test case
/// of its own; CI runs each language's test as a job of its own (.github/workflows/check.yml).
@MainActor
struct ConformanceTests {
    @Test func scenariosDecode() throws {
        #expect(try !Scenario.all(in: Scenario.checkout).isEmpty)
    }

    /// SyntheticModule.c without nodes: the scenarios of display.node.metal4 are skipped.
    @Test(arguments: scenarioNames) func cModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(), skipping: ["node-pass"])
    }

    /// SyntheticModule.c with SyntheticNode.m's nodes.
    @Test(arguments: scenarioNames) func objectiveCModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule(defines: ["TEST_NODE"]))
    }

    /// SDKModule.swift, with FlowModuleSDK.
    @Test(arguments: scenarioNames) func swiftModule(_ name: String) async throws {
        try await expectConformance(name, of: TestModule.sdk())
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

    /// `name` passes, or is skipped if it is in `skipping`, which need display.node.metal4; with no Metal 4 GPU, a
    /// scenario that renders is skipped.
    private func expectConformance(_ name: String, of fixture: TestModule, skipping: Set<String> = []) async throws {
        let outcome = try await ScenarioRunner(bundle: fixture.bundle.url).run(scenario(name))
        let expected: Outcome = skipping.contains(name) ? .skipped("the module does not use display.node.metal4") : .passed
        #expect(outcome == expected || outcome == .skipped("no Metal 4 GPU"), "\(outcome)")
    }
}
