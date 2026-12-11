@testable import FlowMCP
import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

extension MCPHandlerTests {
    @Test func statisticsReportTheFrameGraphAndDisplayNodes() async throws {
        let segment = PlayerStatistics.FrameSegment(
            runtime: "vapoursynth", nodes: ["vapoursynth.script"], outputFrames: 48, time: 96_000_000, frameRate: FrameRate(48)
        )
        let node = PlayerStatistics.NodeStatus(id: "vapoursynth.script", position: .frame(entry: 0), type: "vapoursynth.script", segment: 0)
        stub.controller.provideStatistics {
            PlayerStatistics(
                frameSegments: [segment],
                prereadFrames: 5,
                nodes: [
                    node,
                    PlayerStatistics.NodeStatus(id: "missing", position: .frame(entry: 1), skippedReason: "no node type missing"),
                    PlayerStatistics.NodeStatus(
                        id: "sharpen", position: .display(hook: "scaled", entry: nil), pass: 1, gpuFrames: 4, gpuTime: 2_000_000, sharesPass: true
                    ),
                    PlayerStatistics.NodeStatus(
                        id: "luma.glsl#0@luma",
                        position: .display(hook: "plane(luma)", entry: 0),
                        skippedReason: "plane(luma) is not available",
                        userShader: "luma.glsl"
                    ),
                    PlayerStatistics.NodeStatus(
                        id: "slow.glsl#0@main", position: .display(hook: "main", entry: 1), bypassReason: "took 50.0 ms", userShader: "slow.glsl"
                    ),
                    PlayerStatistics.NodeStatus(id: "blur", position: .display(hook: nil, entry: 0), type: "blur", skippedReason: "blur cannot make nodes"),
                ]
            )
        }
        let statistics = try await JSONValue(decoding: Data(callTool(handler, "statistics").text.utf8))
        #expect(statistics["frameSegments"] == [
            ["runtime": "vapoursynth", "nodes": ["vapoursynth.script"], "bypassReason": .null, "outputFrames": 48, "time": 96_000_000, "frameRate": 48],
        ])
        #expect(statistics["prereadFrames"] == 5)
        let unmeasured: [String: JSONValue] = [
            "type": .null, "segment": .null, "pass": .null, "skippedReason": .null, "bypassReason": .null, "userShader": .null, "gpuFrames": 0,
            "gpuTime": 0, "sharesPass": false,
        ]
        func row(_ fields: [String: JSONValue]) -> JSONValue {
            .object(unmeasured.merging(fields) { _, new in new })
        }
        #expect(statistics["nodes"] == [
            row(["id": "vapoursynth.script", "position": "frame", "type": "vapoursynth.script", "entry": 0, "hook": .null, "segment": 0]),
            row(["id": "missing", "position": "frame", "entry": 1, "hook": .null, "skippedReason": "no node type missing"]),
            row([
                "id": "sharpen", "position": "display", "entry": .null, "hook": "scaled", "pass": 1, "gpuFrames": 4, "gpuTime": 2_000_000, "sharesPass": true,
            ]),
            row([
                "id": "luma.glsl#0@luma", "position": "display", "entry": 0, "hook": "plane(luma)", "skippedReason": "plane(luma) is not available",
                "userShader": "luma.glsl",
            ]),
            row(["id": "slow.glsl#0@main", "position": "display", "entry": 1, "hook": "main", "bypassReason": "took 50.0 ms", "userShader": "slow.glsl"]),
            row(["id": "blur", "position": "display", "type": "blur", "entry": 0, "hook": .null, "skippedReason": "blur cannot make nodes"]),
        ])
        guard case .array(let segments) = statistics["frameSegments"], case .array(let nodes) = statistics["nodes"] else { return }
        for label in Mirror(reflecting: segment).children.compactMap(\.label) {
            #expect(segments.first?[label] != nil, "frameSegments.\(label)")
        }
        for label in Mirror(reflecting: node).children.compactMap(\.label) where label != "position" {
            #expect(nodes.first?[label] != nil, "nodes.\(label)")
        }
    }
}
