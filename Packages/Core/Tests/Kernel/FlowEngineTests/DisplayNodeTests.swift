@_spi(Testing) @testable import FlowEngine
import FlowComponents
import FlowController
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// Modules' display nodes in playback (docs/architecture/rendering.md#hook-points).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DisplayNodeTests {
    /// Plays past the suite's time limit: slow nodes are judged only while playing, which a busy main actor would
    /// otherwise outlast on the default 1 s clip.
    static let outlastingMedia = MockMedia(duration: 60)

    static func nodeSteps(_ plan: DisplayPlan?) -> Int {
        plan.map(nodeIDs)?.count ?? 0
    }

    @Test("Registered nodes run in the plan and reach the runtime; other runtimes' nodes stay out")
    func nodesReachTheRuntime() async throws {
        let harness = Harness(nodes: [MockShaderNode("sharpen"), MockShaderNode("foreign", runtime: RuntimeID("other"))])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let plan = try #require(harness.session.displayPlan)
        #expect(Self.nodeSteps(plan) == 1)
        #expect(plan.passes.count == 3)
        #expect(harness.runtime.nodes.withLock { $0.last } == ["sharpen"])
        #expect(harness.player.statistics.planPassCount == 3)
        #expect(harness.player.statistics.nodes == [
            PlayerStatistics.NodeStatus(id: "sharpen", position: .display(hook: "main", entry: nil), pass: 1),
            PlayerStatistics.NodeStatus(
                id: "foreign", position: .display(hook: "main", entry: nil), skippedReason: "runs on other, not mock-runtime"
            ),
        ])
        await harness.session.shutdown()
        #expect(harness.player.statistics.nodes.isEmpty)
    }

    /// A runtime that cannot run the nodes still shows the video, and later changes still recompile.
    @Test func rejectedNodesFallBackToThePlanWithout() async throws {
        let harness = Harness(runtime: MockDisplayRuntime(rejectsNodes: true), nodes: [MockShaderNode("sharpen")])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)
        #expect(harness.session.displayPlan?.passes.count == 1)
        let node = try #require(harness.player.statistics.nodes.first)
        #expect(node.pass == nil)
        #expect(node.skippedReason?.hasPrefix("pipeline failed: ") == true, "\(node)")
        try harness.player.set(.videoRotate, to: 90)
        #expect(harness.session.displayPlan?.geometry.rotation == .clockwise90)
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)
        await harness.session.shutdown()
    }

    /// docs/architecture/rendering.md#hook-points: statistics list the nodes in the order they run, each in its pass,
    /// and an instance whose hook the picture never reaches with why, while the video plays on.
    @Test func statisticsListDisplayNodesAndUnfiredHooks() async throws {
        let harness = Harness(
            nodes: [MockShaderNode("module", at: .scaled), MockShaderNode("module-main", at: .main)],
            nodeTypes: [MockDisplayNodeType("linear", at: [.linear]), MockDisplayNodeType("first"), MockDisplayNodeType("second")]
        )
        try DisplayNodeInstanceTests.set(harness, ["linear", "first", "second"].map { DisplayNodeInstanceTests.entry($0) })
        try await harness.start()
        #expect(await harness.wait { harness.renders > 3 && DisplayNodeInstanceTests.nodeIDs(harness).count == 4 })
        let plan = try #require(harness.session.displayPlan)
        #expect(Self.nodeIDs(plan) == ["module-main", "first", "second", "module"])
        let nodes = harness.player.statistics.nodes
        #expect(nodes.map(\.id) == ["module-main", "first", "second", "linear", "module"])
        #expect(nodes.map(\.position) == [
            .display(hook: "main", entry: nil), .display(hook: "main", entry: 1), .display(hook: "main", entry: 2),
            .display(hook: "linear", entry: 0), .display(hook: "scaled", entry: nil),
        ])
        let passes = nodes.map(\.pass)
        #expect(passes == [1, 2, 3, nil, 5], "\(passes)")
        #expect(nodes[3].skippedReason == "linear is not available")
        #expect(nodes.allSatisfy { ($0.pass == nil) == ($0.skippedReason != nil) })
        await harness.session.shutdown()
    }

    /// PIPE-10: a node's GPU time is its pass's, which a sampler shares with the built-in steps of its fused pass; an
    /// instance's node carries its type, so rows follow the instance's type, not only its place in the list.
    @Test func statisticsReportEachNodesPassTime() async throws {
        let harness = Harness(nodes: [MockShaderNode("lanczos", at: .scale, isSampler: true)], nodeTypes: [MockDisplayNodeType("a")])
        try DisplayNodeInstanceTests.set(harness, [DisplayNodeInstanceTests.entry("a")])
        try harness.player.set(.renderScale, to: "lanczos")
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && DisplayNodeInstanceTests.nodeIDs(harness) == ["a", "lanczos"] })
        let plan = try #require(harness.session.displayPlan)
        #expect(harness.player.statistics.nodes.allSatisfy { $0.gpuFrames == 0 && $0.gpuTime == 0 }, "Untimed")

        harness.runtime.passTimes.withLock { times in
            times = plan.passes.indices.map { DisplayPassTime(frames: 10, time: UInt64($0 + 1) * 1_000_000) }
        }
        let nodes = harness.player.statistics.nodes
        #expect(nodes.map(\.id) == ["a", "lanczos"])
        let shader = nodes[0]
        let pass = try #require(shader.pass)
        #expect(shader.type == "a")
        #expect(shader.gpuFrames == 10)
        #expect(shader.gpuTime == UInt64(pass + 1) * 1_000_000)
        #expect(!shader.sharesPass)
        let sampler = nodes[1]
        let samplerPass = try #require(sampler.pass)
        #expect(sampler.type == nil)
        #expect(sampler.gpuTime == UInt64(samplerPass + 1) * 1_000_000)
        #expect(sampler.sharesPass)
        await harness.session.shutdown()
    }

    /// PIPE-09: an instance whose passes together ran past the time a frame shows (here 30 fps: 33.3 ms) in each of the
    /// latest timed frames is bypassed with all its passes while playback goes on; a value only another node reads does
    /// not retry it.
    @Test func slowNodesAreBypassed() async throws {
        let strength = PropertyKey<Double>("test.strength")
        let harness = Harness(
            media: Self.outlastingMedia,
            nodes: [MockShaderNode("module", at: .scaled, properties: [strength.name])],
            nodeTypes: [MockDisplayNodeType("slow", at: [.main, .main])]
        )
        try harness.player.makeRegistrar(owner: "module").register(PropertyDescriptor(strength, default: 0.5, summary: "Strength."))
        try DisplayNodeInstanceTests.set(harness, [DisplayNodeInstanceTests.entry("slow")])
        try await harness.start()
        #expect(await harness.wait { harness.renders > 3 && DisplayNodeInstanceTests.nodeIDs(harness) == ["slow", "slow", "module"] })
        let plan = try #require(harness.session.displayPlan)
        let slowPass = try #require(harness.player.statistics.nodes[1].pass)
        func time(_ slow: UInt64) {
            harness.runtime.passTimes.withLock { times in
                times = plan.passes.indices.map { index in
                    let least: UInt64 = index == slowPass ? slow : 1_000_000
                    return DisplayPassTime(frames: 8, time: least * 8, recentMinimum: least)
                }
            }
        }

        time(32_000_000)
        try await Task.sleep(for: .milliseconds(200))
        try #require(harness.session.state == .playing, "Judged only while playing")
        #expect(harness.session.displayPlan == plan, "Within a frame's time")

        time(50_000_000)
        try #require(harness.session.state == .playing, "Judged only while playing")
        #expect(await harness.wait { harness.session.displayPlan.map(Self.nodeIDs) == ["module"] })
        let reason = "slow took at least 51.0 ms of GPU time per frame over its 2 passes, over the 33.3 ms a frame shows; runs again after 30 s of playback"
        let nodes = harness.player.statistics.nodes
        #expect(nodes.map(\.bypassReason) == [reason, reason, nil])
        #expect(nodes.map(\.pass) == [nil, nil, 1])
        let renders = harness.renders
        #expect(await harness.wait { harness.renders > renders + 3 }, "Plays on")

        harness.runtime.passTimes.withLock { $0 = [] }
        try harness.player.set(strength, to: 0.7)
        #expect(harness.session.displayPlan.map(Self.nodeIDs) == ["module"])
        #expect(harness.player.statistics.nodes.map(\.bypassReason) == [reason, reason, nil])
        await harness.session.shutdown()
    }

    /// PIPE-09: an instance is bypassed by the sum of its passes' times, each of which may be within a frame's time,
    /// once every pass has been timed in the latest frames; a module's node only by its own pass.
    @Test func slowInstanceIsJudgedOnceEveryPassIsTimed() async throws {
        let harness = Harness(
            media: Self.outlastingMedia,
            nodes: [MockShaderNode("module", at: .scaled)],
            nodeTypes: [MockDisplayNodeType("a4k", at: [.main, .main, .main])]
        )
        try DisplayNodeInstanceTests.set(harness, [DisplayNodeInstanceTests.entry("a4k")])
        try await harness.start()
        #expect(await harness.wait { harness.renders > 3 && DisplayNodeInstanceTests.nodeIDs(harness) == ["a4k", "a4k", "a4k", "module"] })
        let plan = try #require(harness.session.displayPlan)
        let passes = harness.player.statistics.nodes.map(\.pass)
        func time(shader: UInt64, module: UInt64, untimed: Int? = nil) {
            harness.runtime.passTimes.withLock { times in
                times = plan.passes.indices.map { index in
                    if index == untimed { return DisplayPassTime(frames: 7, time: 7 * shader) }
                    let least = index == passes[3] ? module : passes.prefix(3).contains(index) ? shader : 1_000_000
                    return DisplayPassTime(frames: 8, time: least * 8, recentMinimum: least)
                }
            }
        }

        time(shader: 11_000_000, module: 30_000_000)
        try await Task.sleep(for: .milliseconds(200))
        try #require(harness.session.state == .playing, "Judged only while playing")
        #expect(harness.session.displayPlan == plan, "33.0 ms together")

        time(shader: 20_000_000, module: 30_000_000, untimed: passes[1])
        try await Task.sleep(for: .milliseconds(200))
        try #require(harness.session.state == .playing, "Judged only while playing")
        #expect(harness.session.displayPlan == plan, "A pass not yet timed in the latest frames")

        time(shader: 12_000_000, module: 30_000_000)
        #expect(await harness.wait { harness.session.displayPlan.map(Self.nodeIDs) == ["module"] })
        let reason = "a4k took at least 36.0 ms of GPU time per frame over its 3 passes, over the 33.3 ms a frame shows; runs again after 30 s of playback"
        #expect(harness.player.statistics.nodes.map(\.bypassReason) == [reason, reason, reason, nil])

        let modulePlan = try #require(harness.session.displayPlan)
        harness.runtime.passTimes.withLock { times in
            times = modulePlan.passes.indices.map { _ in DisplayPassTime(frames: 8, time: 8 * 40_000_000, recentMinimum: 40_000_000) }
        }
        try #require(harness.session.state == .playing, "Judged only while playing")
        #expect(await harness.wait { harness.session.displayPlan.map(Self.nodeIDs) == [] })
        #expect(harness.player.statistics.nodes.last?.bypassReason
            == "module took at least 40.0 ms of GPU time per frame, over the 33.3 ms a frame shows; runs again after 30 s of playback")
        await harness.session.shutdown()
    }

    /// A node's strength the module registers: off leaves it out, and each change recompiles with the new value.
    @Test func nodePropertiesRecompile() async throws {
        let strength = PropertyKey<Double>("test.strength")
        let node = MockShaderNode("sharpen", at: .scaled, properties: [strength.name])
        let harness = Harness(nodes: [node])
        try harness.player.makeRegistrar(owner: "module").register(PropertyDescriptor(strength, default: 0, summary: "Strength."))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)

        try harness.player.set(strength, to: 0.5)
        #expect(Self.nodeSteps(harness.session.displayPlan) == 1)
        #expect(node.configured.withLock { $0.last } == [strength.name: .double(0.5)])
        try harness.player.set(strength, to: 0)
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)
        await harness.session.shutdown()
    }

    /// PIPE-04: paused, a value a node reads draws the frame again, though the plan is unchanged: a new pipeline runs
    /// the node's state for the new value, and the old one's goes with it.
    @Test func nodePropertyRedrawsWhilePaused() async throws {
        let strength = PropertyKey<Double>("test.strength")
        let node = MockShaderNode("sharpen", at: .scaled, properties: [strength.name])
        let harness = Harness(nodes: [node])
        try harness.player.makeRegistrar(owner: "module").register(PropertyDescriptor(strength, default: 0.5, summary: "Strength."))
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready && harness.renders > 0 })
        let plan = harness.session.displayPlan
        try await Task.sleep(for: .milliseconds(100))
        let (pipelines, renders) = (harness.runtime.plans.withLock(\.count), harness.renders)

        try harness.player.set(strength, to: 0.7)
        #expect(harness.session.displayPlan == plan)
        #expect(harness.runtime.plans.withLock(\.count) == pipelines + 1)
        #expect(harness.runtime.stateContexts.withLock { $0.last?.first??.properties } == [strength.name: .double(0.7)])
        #expect(await harness.wait { harness.renders > renders })
        #expect(await harness.wait { node.liveStates.load(ordering: .acquiring) == 1 }, "The old pipeline's state released")
        await harness.session.shutdown()
    }

    /// `render.scale` picks among `render.scalers`; `render.scale-light` moves the scaler into linear light.
    @Test func scalerProperties() async throws {
        let harness = Harness(nodes: [MockShaderNode("lanczos", at: .scale), MockShaderNode("spline36", at: .scale)])
        #expect(harness.player.value(of: .renderScalers) == ["lanczos", "spline36"])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let ids = { harness.session.displayPlan.map(DisplayNodeTests.nodeIDs) ?? [] }
        #expect(ids().isEmpty, "Bilinear by default")
        #expect(harness.session.displayPlan?.passes.count == 1)

        try harness.player.set(.renderScale, to: "spline36")
        #expect(ids() == ["spline36"])
        try harness.player.set(.renderScale, to: "auto")
        #expect(ids() == ["lanczos"])

        try harness.player.set(.renderScaleLight, to: .gamma)
        let gamma = try #require(harness.session.displayPlan)
        try harness.player.set(.renderScaleLight, to: .linear)
        let linear = try #require(harness.session.displayPlan)
        #expect(gamma.passes.count == 3)
        #expect(linear.passes.count == 3)
        #expect(linear.textures.first?.name == .linear)
        #expect(gamma.textures.first?.name == .main)
        await harness.session.shutdown()
    }

    /// `render.tonemap` picks who tone maps HDR among the compositor, BT.2390, and `render.tonemappers`; statistics
    /// show it.
    @Test func toneMapProperties() async throws {
        let pq = ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited)
        let harness = Harness(media: MockMedia(videoColor: pq), nodes: [MockShaderNode("hable", at: .tonemap)])
        #expect(harness.player.value(of: .renderToneMappers) == ["hable"])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let toneMapper = { harness.player.statistics.video?.output?.toneMapper }
        #expect(toneMapper() == "system")
        #expect(harness.session.displayPlan?.output.color.toneMapping != ToneMapping.none)

        try harness.player.set(.renderToneMap, to: "bt2390")
        #expect(toneMapper() == "bt2390")
        #expect(harness.session.displayPlan?.output.color.toneMapping == ToneMapping.none)
        try harness.player.set(.renderToneMap, to: "hable")
        #expect(toneMapper() == "hable")
        #expect(harness.session.displayPlan.map(DisplayNodeTests.nodeIDs) == ["hable"])
        try harness.player.set(.renderToneMap, to: "auto")
        #expect(toneMapper() == "system")
        await harness.session.shutdown()
    }

    /// `render.dither` recompiles: Minimal dithers only when asked to; `render.ditherers` lists the nodes.
    @Test func ditherProperty() async throws {
        let harness = Harness(nodes: [MockShaderNode("fruit", at: .dither)])
        #expect(harness.player.value(of: .renderDitherers) == ["fruit"])
        try await harness.start(paused: true)
        #expect(await harness.wait { harness.session.state == .ready })
        let dither = { () -> DisplayStep.Dither? in
            guard case .fused(let pass) = harness.session.displayPlan?.passes.last else { return nil }
            return pass.dither
        }
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)
        try harness.player.set(.renderDither, to: "ordered")
        #expect(dither() == .init(bitDepth: 8))
        try harness.player.set(.renderDither, to: "fruit")
        #expect(harness.session.displayPlan.map(DisplayNodeTests.nodeIDs) == ["fruit"])
        try harness.player.set(.renderDither, to: "no")
        #expect(harness.session.displayPlan?.passes.count == 1)
        #expect(Self.nodeSteps(harness.session.displayPlan) == 0)
        await harness.session.shutdown()
    }

    /// `render.node-types` follows the node types registered, also after the session starts, with the files of their
    /// `.file` parameters, their module, their graph, and whether users add them; `render.frame-nodes` then normalizes by them.
    @Test func nodeTypesFollowTheStore() async throws {
        let harness = Harness()
        #expect(harness.player.value(of: .renderNodeTypes).isEmpty)
        let owner = RegistrationOwner(id: "later")
        harness.store.add(owner)
        let radius = NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))
        let script = NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))
        let type = MockNodeType("blur", parameters: [radius, script], files: ["script": ["a.vpy"], "radius": ["ignored"]])
        try harness.store.makeRegistrar(owner: owner).register(type)
        try harness.store.makeRegistrar(owner: owner).register(MockNodeType("svp", graph: .display, isAddable: false))
        #expect(harness.player.value(of: .renderNodeTypes) == [
            PlayerNodeType(
                id: "blur", title: "blur", runtime: "mock-frame", module: "later", parameters: [radius, script], files: ["script": ["a.vpy"]]
            ),
            PlayerNodeType(id: "svp", title: "svp", runtime: "mock-frame", module: "later", graph: .display, isAddable: false),
        ])
        try harness.player.set(.renderFrameNodes, to: [["type": .string("blur")]])
        #expect(harness.player.value(of: .renderFrameNodes) == [
            ["type": .string("blur"), "bypass": .bool(false), "radius": .int(2), "script": .string("")],
        ])
        harness.store.removeAll(ownedBy: owner)
        #expect(harness.player.value(of: .renderNodeTypes).isEmpty)
        await harness.session.shutdown()
    }

    /// Node passes and samplers, in plan order.
    static func nodeIDs(_ plan: DisplayPlan) -> [String] {
        plan.passes.compactMap { pass in
            switch pass {
            case .node(let pass): pass.node.id
            case .fused(let pass): if case .sampler(let node, _) = pass.fetch { node.id } else { nil }
            }
        }
    }
}
