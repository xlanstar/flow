import FlowController
import FlowPlayerAPI
import Foundation
import Testing

/// `render.frame-nodes` and `render.display-nodes` normalize by the types `render.node-types` lists when written.
@MainActor
struct NodeListNormalizerTests {
    nonisolated static let lists: [PropertyKey<[PropertyObject]>] = [.renderFrameNodes, .renderDisplayNodes]

    static let blur = PlayerNodeType(
        id: "blur",
        title: "Blur",
        runtime: "mock-frame",
        parameters: [
            NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2)),
            NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "slow"]), defaultValue: .string("fast")),
        ]
    )

    let player = PlayerController()

    var descriptor: PropertyDescriptor {
        get throws { try #require(player.properties.first { $0.name == PropertyKey<[PropertyObject]>.renderFrameNodes.name }) }
    }

    @Test(arguments: lists)
    func isSavableAndStartsEmpty(list: PropertyKey<[PropertyObject]>) throws {
        #expect(try #require(player.properties.first { $0.name == list.name }).isSavable)
        #expect(player.value(of: list).isEmpty)
        #expect(throws: PropertyError.readOnly("render.node-types")) { try player.set(.renderNodeTypes, to: [Self.blur]) }
    }

    @Test(arguments: lists)
    func normalizesParametersOfRegisteredTypes(list: PropertyKey<[PropertyObject]>) throws {
        player.publish(.renderNodeTypes, [Self.blur])
        try player.set(list, to: [["type": .string("blur"), "radius": .double(9.4), "mode": .int(1), "note": .bool(true)]])
        #expect(player.value(of: list) == [
            ["type": .string("blur"), "radius": .int(8), "mode": .string("fast"), "note": .bool(true), "bypass": .bool(false)],
        ])
    }

    /// An entry of a type no module offers, e.g. of a disabled module, stays as it is but for `bypass`, until a module
    /// registers the type.
    @Test(arguments: lists)
    func keepsEntriesOfOtherTypes(list: PropertyKey<[PropertyObject]>) {
        let entry: PropertyObject = ["type": .string("blur"), "radius": .string("x"), "bypass": .bool(true)]
        let other: PropertyObject = ["type": .string("other"), "x": .int(1)]
        #expect(player.replaceUserSettings([list.name: .array([.object(entry), .object(other)])]).isEmpty)
        #expect(player.value(of: list) == [entry, ["type": .string("other"), "x": .int(1), "bypass": .bool(false)]])
        player.publish(.renderNodeTypes, [Self.blur])
        #expect(player.value(of: list).first == ["type": .string("blur"), "radius": .int(2), "bypass": .bool(true), "mode": .string("fast")])
        #expect(player.value(of: list).last?["x"] == .int(1))
    }

    @Test(arguments: [
        PropertyValue.array([.object(["bypass": .bool(true)])]),
        .array([.object(["type": .string("")])]),
        .array([.object(["type": .int(1)])]),
        .array([.string("blur")]),
        .object(["type": .string("blur")]),
    ])
    func rejectsEntriesWithoutAType(value: PropertyValue) {
        #expect(throws: PropertyError.invalidValue("render.frame-nodes")) { try player.set(property: "render.frame-nodes", to: value) }
    }

    /// What settings report: parts that took their defaults, by index and key.
    @Test func reportsInvalidParts() throws {
        player.publish(.renderNodeTypes, [Self.blur])
        let value = PropertyValue.array([
            .object(["type": .string("blur"), "radius": .int(20)]),
            .object(["type": .string("blur"), "bypass": .string("yes"), "mode": .string("medium")]),
            .object(["type": .string("other"), "bypass": .int(0)]),
        ])
        #expect(try descriptor.invalidParts(of: value) == ["[1].bypass", "[1].mode", "[2].bypass"])
        #expect(try descriptor.invalidParts(of: .string("blur")).isEmpty)
    }
}
