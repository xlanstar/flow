import FlowPlayerAPI
import Foundation
import Testing

struct PlayerNodeTypeTests {
    static let strength = NodeParameter(name: "strength", title: "Strength", kind: .number(0...10, isInteger: false), defaultValue: .double(1))
    static let radius = NodeParameter(name: "radius", title: "Radius", kind: .number(1...8, isInteger: true), defaultValue: .int(2))
    static let enabled = NodeParameter(name: "enabled", title: "Enabled", kind: .bool, defaultValue: .bool(true))
    static let mode = NodeParameter(name: "mode", title: "Mode", kind: .choice(["fast", "slow"]), defaultValue: .string("fast"))
    static let script = NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))

    @Test(arguments: [
        (strength, PropertyValue.double(2.5), PropertyValue?.some(.double(2.5))),
        (strength, .int(20), .double(10)),
        (strength, .double(-1), .double(0)),
        (strength, .double(.infinity), nil),
        (strength, .string("2"), nil),
        (radius, .double(3.6), .int(4)),
        (radius, .int(0), .int(1)),
        (enabled, .bool(false), .bool(false)),
        (enabled, .int(1), nil),
        (mode, .string("slow"), .string("slow")),
        (mode, .string("medium"), nil),
        (script, .string("qtgmc.vpy"), .string("qtgmc.vpy")),
        (script, .string(""), .string("")),
        (script, .string("../x.vpy"), nil),
        (script, .string("/tmp/x.vpy"), nil),
        (script, .string(".hidden.vpy"), nil),
        (script, .bool(true), nil),
    ])
    func normalizesByKind(parameter: NodeParameter, value: PropertyValue, expected: PropertyValue?) {
        #expect(parameter.normalize(value) == expected)
    }

    @Test func normalizesAnEntry() {
        let type = PlayerNodeType(id: "blur", title: "Blur", runtime: "mock", parameters: [Self.strength, Self.radius, Self.mode])
        let entry: PropertyObject = ["type": .string("blur"), "mode": .string("medium"), "strength": .int(20), "note": .string("kept")]
        let (normalized, invalidKeys) = type.normalize(entry)
        // Missing parameters go last, at their defaults; keys no parameter takes stay.
        #expect(normalized == [
            "type": .string("blur"), "mode": .string("fast"), "strength": .double(10), "note": .string("kept"), "radius": .int(2),
        ])
        #expect(invalidKeys == ["mode"])
    }

    @Test func convertsThroughPropertyValue() {
        let types = [PlayerNodeType(id: "blur", title: "Blur", runtime: "mock", parameters: [Self.strength])]
        #expect([PlayerNodeType].propertyType == .array(.nodeType))
        #expect([PlayerNodeType](propertyValue: types.propertyValue) == types)
        #expect(PlayerNodeType(propertyValue: .object([:])) == nil)
    }
}
