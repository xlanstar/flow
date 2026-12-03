import FlowPlayerAPI
import Testing

struct PropertyObjectTests {
    @Test func keepsKeysInOrder() {
        var object: PropertyObject = ["type": .string("a"), "bypass": .bool(false)]
        object["strength"] = .int(2)
        object["type"] = .string("b")
        #expect(object.keys == ["type", "bypass", "strength"])
        #expect(object["type"] == .string("b"))
        object["bypass"] = nil
        #expect(object.keys == ["type", "strength"])
        #expect(object.members.map(\.key) == ["type", "strength"])
        #expect(object.members.map(\.value) == [.string("b"), .int(2)])
    }

    /// As JSON reads an object: the last value counts, at the key's first place.
    @Test func repeatedKeyKeepsItsFirstPlace() {
        let object = PropertyObject([("a", .int(1)), ("b", .int(2)), ("a", .int(3))])
        #expect(object.keys == ["a", "b"])
        #expect(object["a"] == .int(3))
    }

    @Test func orderMatters() {
        let ab: PropertyObject = ["a": .int(1), "b": .int(2)]
        let ba: PropertyObject = ["b": .int(2), "a": .int(1)]
        #expect(ab != ba)
    }

    @Test func convertsThroughPropertyValue() {
        let nodes: [PropertyObject] = [["type": .string("a")]]
        #expect([PropertyObject].propertyType == .array(.object))
        #expect([PropertyObject](propertyValue: nodes.propertyValue) == nodes)
        #expect(PropertyObject(propertyValue: .string("a")) == nil)
        #expect(PropertyObject.placeholder.keys.isEmpty)
    }
}
