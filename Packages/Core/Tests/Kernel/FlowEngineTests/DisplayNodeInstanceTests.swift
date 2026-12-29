@_spi(Testing) @testable import FlowEngine
import FlowComponents
import FlowController
import FlowGraph
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// The instances of `render.display-nodes` in playback (docs/architecture/rendering.md#node-types-and-parameters).
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DisplayNodeInstanceTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...1, isInteger: false), defaultValue: .double(0.5))

    static func entry(_ type: String, bypass: Bool = false, _ arguments: [String: PropertyValue] = [:]) -> PropertyObject {
        var entry: PropertyObject = ["type": .string(type), "bypass": .bool(bypass)]
        for (name, value) in arguments {
            entry[name] = value
        }
        return entry
    }

    static func set(_ harness: Harness, _ entries: [PropertyObject]) throws {
        try harness.player.set(.renderDisplayNodes, to: entries)
    }

    static func nodeIDs(_ harness: Harness) -> [String] {
        harness.session.displayPlan.map(DisplayNodeTests.nodeIDs) ?? []
    }

    static func displayStatuses(_ harness: Harness) -> [PlayerStatistics.NodeStatus] {
        harness.player.statistics.nodes.filter { if case .display = $0.position { true } else { false } }
    }

    @Test("Within a hook, instances run after modules' nodes, in list order, each with its arguments")
    func instancesRunInListOrder() async throws {
        let a = MockDisplayNodeType("a", parameters: [Self.strength])
        let b = MockDisplayNodeType("b", at: [.main, .scaled])
        let harness = Harness(nodes: [MockShaderNode("module", at: .main)], nodeTypes: [a, b])
        try Self.set(harness, [Self.entry("b"), Self.entry("a", ["strength": .double(0.25)])])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.nodeIDs(harness) == ["module", "b", "a", "b"] })
        #expect(a.made.withLock { $0.last?.first?.configuredArguments.withLock { $0.last } } == ["strength": .double(0.25)])
        #expect(Self.displayStatuses(harness).map(\.position) == [
            .display(hook: "main", entry: nil), .display(hook: "main", entry: 0), .display(hook: "main", entry: 1), .display(hook: "scaled", entry: 0),
        ])
        #expect(Self.displayStatuses(harness).map(\.type) == [nil, "b", "a", "b"])
        #expect(!a.madeOnMainThread.load(ordering: .relaxed) && !b.madeOnMainThread.load(ordering: .relaxed), "Made off the main actor")
        await harness.session.shutdown()
    }

    @Test("Reordering reuses the nodes; other arguments make them again unless the type updates them")
    func instancesAreReused() async throws {
        let made = MockDisplayNodeType("made", parameters: [Self.strength])
        let updated = MockDisplayNodeType("updated", parameters: [Self.strength], updates: true)
        let harness = Harness(nodeTypes: [made, updated])
        try Self.set(harness, [Self.entry("made"), Self.entry("updated")])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.nodeIDs(harness) == ["made", "updated"] })

        try Self.set(harness, [Self.entry("updated"), Self.entry("made")])
        #expect(await harness.wait { Self.nodeIDs(harness) == ["updated", "made"] })
        #expect(made.makes.withLock(\.count) == 1 && updated.makes.withLock(\.count) == 1)

        let plan = harness.session.displayPlan
        let (pipelines, renders) = (harness.runtime.plans.withLock(\.count), harness.renders)
        try Self.set(harness, [Self.entry("updated", ["strength": .double(0.75)]), Self.entry("made")])
        #expect(updated.updated.withLock { $0 } == [["strength": .double(0.75)]])
        #expect(updated.makes.withLock(\.count) == 1)
        let node = try #require(updated.made.withLock { $0.first?.first })
        #expect(node.configuredArguments.withLock { $0.last } == ["strength": .double(0.75)])
        #expect(harness.session.displayPlan == plan, "The same nodes")
        #expect(harness.runtime.plans.withLock(\.count) == pipelines + 1, "A pipeline of the new states")
        #expect(harness.runtime.stateContexts.withLock { $0.last?.first??.arguments } == ["strength": .double(0.75)])
        #expect(await harness.wait { harness.renders > renders }, "Drawn again with them")
        #expect(await harness.wait { node.liveStates.load(ordering: .acquiring) == 1 }, "The old pipeline's state released")

        try Self.set(harness, [Self.entry("updated", ["strength": .double(0.75)]), Self.entry("made", ["strength": .double(1)])])
        #expect(await harness.wait { made.makes.withLock(\.count) == 2 })
        #expect(made.updated.withLock { $0 } == [["strength": .double(1)]], "Asked first")
        await harness.session.shutdown()
    }

    @Test("A bypassed entry keeps its nodes out of the plan without making them again")
    func bypassKeepsTheNodes() async throws {
        let type = MockDisplayNodeType("a")
        let harness = Harness(nodeTypes: [type])
        try Self.set(harness, [Self.entry("a")])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.nodeIDs(harness) == ["a"] })

        try Self.set(harness, [Self.entry("a", bypass: true)])
        #expect(Self.nodeIDs(harness).isEmpty)
        #expect(Self.displayStatuses(harness) == [
            PlayerStatistics.NodeStatus(id: "a", position: .display(hook: "main", entry: 0), type: "a", skippedReason: "bypassed"),
        ])
        try Self.set(harness, [Self.entry("a")])
        #expect(Self.nodeIDs(harness) == ["a"])
        #expect(type.makes.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    @Test("An entry turned off says only that, also of a type not registered or one that cannot make nodes")
    func turnedOffEntriesSayOnlyThat() async throws {
        let harness = Harness(nodeTypes: [MockDisplayNodeType("failing", failsToMake: true)])
        try Self.set(harness, [Self.entry("missing", bypass: true), Self.entry("failing", bypass: true)])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.displayStatuses(harness).count == 2 })
        #expect(Self.displayStatuses(harness).map(\.skippedReason) == ["bypassed", "bypassed"])
        try Self.set(harness, [Self.entry("missing"), Self.entry("failing")])
        #expect(await harness.wait {
            Self.displayStatuses(harness).map(\.skippedReason) == ["no node type missing", "failing cannot make nodes"]
        })
        await harness.session.shutdown()
    }

    @Test("Entries left out before they make nodes follow the Display Graph's nodes, by entry")
    func entriesLeftOut() async throws {
        let harness = Harness(
            nodes: [MockShaderNode("module", at: .main)],
            nodeTypes: [
                MockDisplayNodeType("failing", failsToMake: true), MockNodeType("frame"), MockDisplayNodeType("scaler", at: [.scale]),
                MockNodeType("misplaced", graph: .display),
            ]
        )
        try Self.set(harness, [Self.entry("missing"), Self.entry("frame"), Self.entry("failing"), Self.entry("scaler"), Self.entry("misplaced")])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.displayStatuses(harness).count == 6 })
        #expect(Self.displayStatuses(harness) == [
            PlayerStatistics.NodeStatus(id: "module", position: .display(hook: "main", entry: nil), pass: 1),
            PlayerStatistics.NodeStatus(
                id: "scaler", position: .display(hook: "scale", entry: 3), type: "scaler", skippedReason: "render.scale chooses the node at scale"
            ),
            PlayerStatistics.NodeStatus(id: "missing", position: .display(hook: nil, entry: 0), type: "missing", skippedReason: "no node type missing"),
            PlayerStatistics.NodeStatus(
                id: "frame", position: .display(hook: nil, entry: 1), type: "frame", skippedReason: "frame node type in the Display list"
            ),
            PlayerStatistics.NodeStatus(
                id: "failing", position: .display(hook: nil, entry: 2), type: "failing", skippedReason: "failing cannot make nodes"
            ),
            PlayerStatistics.NodeStatus(
                id: "misplaced", position: .display(hook: nil, entry: 4), type: "misplaced",
                skippedReason: "misplaced made a node placed in the Frame Graph"
            ),
        ])
        #expect(harness.player.value(of: .renderScalers).isEmpty, "Not a choice of render.scale")
        await harness.session.shutdown()
    }

    /// Made apart from any media: editors show why an entry made no nodes before a video opens.
    @Test("Entries left out are listed without a video")
    func entriesLeftOutWithoutVideo() async throws {
        let harness = Harness(nodeTypes: [MockDisplayNodeType("failing", failsToMake: true), MockDisplayNodeType("a")])
        try Self.set(harness, [Self.entry("a"), Self.entry("failing")])
        #expect(await harness.wait { !harness.player.statistics.nodes.isEmpty })
        #expect(harness.player.statistics.video == nil)
        #expect(harness.player.statistics.nodes == [
            PlayerStatistics.NodeStatus(
                id: "failing", position: .display(hook: nil, entry: 1), type: "failing", skippedReason: "failing cannot make nodes"
            ),
        ])
        await harness.session.shutdown()
    }

    @Test("A type registered after its entries makes them; registered again, it makes them again, its nodes running meanwhile")
    func registeredTypesMakeTheirEntries() async throws {
        let harness = Harness()
        try Self.set(harness, [Self.entry("a")])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.displayStatuses(harness).map(\.skippedReason) == ["no node type a"] })

        let owner = RegistrationOwner(id: "shaders")
        harness.store.add(owner)
        let registrar = harness.store.makeRegistrar(owner: owner)
        let first = MockDisplayNodeType("a")
        try registrar.register(first)
        #expect(await harness.wait { Self.nodeIDs(harness) == ["a"] })

        let gate = MockGate()
        let second = MockDisplayNodeType("a", gate: gate)
        try registrar.unregister(first)
        try registrar.register(second)
        #expect(await harness.wait { gate.arrivals.load(ordering: .relaxed) == 1 })
        let running = try #require(harness.session.binding?.nodes)
        #expect(running.count == 1 && running.first?.node === first.made.withLock { $0.first?.first }, "Not left out while made")
        #expect(Self.displayStatuses(harness).map(\.skippedReason) == [nil])
        gate.open()
        #expect(await harness.wait {
            let made = second.made.withLock { $0.first?.first }
            return made != nil && harness.session.binding?.nodes.first?.node === made
        })
        #expect(first.makes.withLock(\.count) == 1 && second.makes.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    @Test("An entry whose make failed makes no more when other components change")
    func failedEntryWaitsForItsInputs() async throws {
        let failing = MockDisplayNodeType("failing", failsToMake: true)
        let harness = Harness(nodeTypes: [failing])
        try Self.set(harness, [Self.entry("failing")])
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.displayStatuses(harness).map(\.skippedReason) == ["failing cannot make nodes"] })

        let owner = RegistrationOwner(id: "other")
        harness.store.add(owner)
        try harness.store.makeRegistrar(owner: owner).register(MockShaderNode("other", at: .main))
        #expect(await harness.wait { Self.nodeIDs(harness) == ["other"] })
        #expect(failing.makes.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    @Test("A change while a build makes nodes stops it before its next entry and builds again after it")
    func supersededBuildStops() async throws {
        let gate = MockGate()
        let slow = MockDisplayNodeType("slow", gate: gate)
        let fast = MockDisplayNodeType("fast", parameters: [Self.strength])
        let harness = Harness(nodeTypes: [slow, fast])
        try Self.set(harness, [Self.entry("slow"), Self.entry("fast")])
        #expect(await harness.wait { gate.arrivals.load(ordering: .relaxed) == 1 })
        try Self.set(harness, [Self.entry("fast", ["strength": .double(1)])])
        gate.open()
        try await harness.start(paused: true)
        #expect(await harness.wait { Self.nodeIDs(harness) == ["fast"] })
        #expect(fast.makes.withLock { $0 } == [["strength": .double(1)]])
        #expect(slow.makes.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    /// PIPE-09: an instance is bypassed by the sum of its passes' times; other arguments retry it, a value only a
    /// module's node reads does not.
    @Test func slowInstanceIsBypassedByItsPassesTogether() async throws {
        let property = PropertyKey<Double>("test.strength")
        let type = MockDisplayNodeType("a4k", at: [.main, .main], parameters: [Self.strength], updates: true)
        let harness = Harness(
            media: DisplayNodeTests.outlastingMedia,
            nodes: [MockShaderNode("module", at: .scaled, properties: [property.name])],
            nodeTypes: [type]
        )
        try harness.player.makeRegistrar(owner: "module").register(PropertyDescriptor(property, default: 0.5, summary: "Strength."))
        try Self.set(harness, [Self.entry("a4k")])
        try await harness.start()
        #expect(await harness.wait { Self.nodeIDs(harness) == ["a4k", "a4k", "module"] })
        let plan = try #require(harness.session.displayPlan)
        let passes = Self.displayStatuses(harness).map(\.pass)
        harness.runtime.passTimes.withLock { times in
            times = plan.passes.indices.map { index in
                let least: UInt64 = passes.prefix(2).contains(index) ? 20_000_000 : 1_000_000
                return DisplayPassTime(frames: 8, time: least * 8, recentMinimum: least)
            }
        }
        #expect(await harness.wait { Self.nodeIDs(harness) == ["module"] })
        let reason = "a4k took at least 40.0 ms of GPU time per frame over its 2 passes, over the 33.3 ms a frame shows; runs again after 30 s of playback"
        #expect(Self.displayStatuses(harness).map(\.bypassReason) == [reason, reason, nil])
        // Turned off, it is no longer told as too slow.
        try Self.set(harness, [Self.entry("a4k", bypass: true)])
        #expect(Self.displayStatuses(harness).map(\.bypassReason) == [nil, nil, nil])
        #expect(Self.displayStatuses(harness).map(\.skippedReason) == ["bypassed", "bypassed", nil])
        try Self.set(harness, [Self.entry("a4k")])
        #expect(Self.displayStatuses(harness).map(\.bypassReason) == [reason, reason, nil])

        harness.runtime.passTimes.withLock { $0 = [] }
        try harness.player.set(property, to: 0.7)
        #expect(Self.nodeIDs(harness) == ["module"])
        try Self.set(harness, [Self.entry("a4k", ["strength": .double(1)])])
        #expect(Self.nodeIDs(harness) == ["a4k", "a4k", "module"])
        #expect(type.makes.withLock(\.count) == 1)
        await harness.session.shutdown()
    }

    /// A module's node bypassed for its time runs again once a value it reads changes.
    @Test func bypassedNodeRetriesOnItsValue() async throws {
        let property = PropertyKey<Double>("test.strength")
        let harness = Harness(media: DisplayNodeTests.outlastingMedia, nodes: [
            MockShaderNode("module", at: .scaled, properties: [property.name]), MockShaderNode("other", at: .main),
        ])
        try harness.player.makeRegistrar(owner: "module").register(PropertyDescriptor(property, default: 0.5, summary: "Strength."))
        try await harness.start()
        #expect(await harness.wait { Self.nodeIDs(harness) == ["other", "module"] })
        let plan = try #require(harness.session.displayPlan)
        harness.runtime.passTimes.withLock { times in
            times = plan.passes.indices.map { _ in DisplayPassTime(frames: 8, time: 8 * 40_000_000, recentMinimum: 40_000_000) }
        }
        #expect(await harness.wait { Self.nodeIDs(harness).isEmpty })
        harness.runtime.passTimes.withLock { $0 = [] }
        try harness.player.set(property, to: 0.7)
        #expect(Self.nodeIDs(harness) == ["module"])
        await harness.session.shutdown()
    }
}
