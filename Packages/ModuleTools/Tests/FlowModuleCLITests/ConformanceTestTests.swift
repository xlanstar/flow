@testable import FlowModuleCLI
import Foundation
import Testing

/// `flow-module test` with a stand-in for flow-module-conformance that records its arguments and fails if one is `fails`.
struct ConformanceTestTests {
    let directory: TemporaryDirectory
    let runner: URL

    init() throws {
        directory = try TemporaryDirectory()
        runner = try directory.write("""
        #!/bin/sh
        printf '%s\\n' "$@" > "$(dirname "$0")/arguments"
        for argument; do [ "$argument" = fails ] && exit 1; done
        exit 0
        """, to: ConformanceTest.runnerName)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runner.path)
    }

    private var arguments: [String] {
        get throws { try String(contentsOf: directory.url("arguments"), encoding: .utf8).split(separator: "\n").map(String.init) }
    }

    @Test func passesTheScenariosAndModule() throws {
        let test = ConformanceTest(
            spec: true, runner: runner, scenarios: directory.url, names: ["retire", "revoked"], module: directory.url("a.flowmodule")
        )
        try test.run()
        #expect(try arguments == [
            "--spec",
            "--scenarios",
            directory.url.path,
            "--scenario",
            "retire",
            "--scenario",
            "revoked",
            directory.url("a.flowmodule").path,
        ])
    }

    @Test func findsTheRunnerNextToTheTool() throws {
        try ConformanceTest(module: directory.url("bundle")).run(toolDirectory: directory.url)
        #expect(try arguments == [directory.url("bundle").path])
    }

    @Test func failsWhenAScenarioFails() {
        let test = ConformanceTest(runner: runner, names: ["x", "fails"], module: directory.url("bundle"))
        #expect(throws: ToolError("flow-module-conformance exited with 1")) { try test.run() }
    }
}
