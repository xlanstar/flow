import FlowMedia
import FlowPlayerAPI
import Foundation
import Testing

struct PropertyValueJSONTests {
    /// Decoding the encoding: numbers come back as `.double` and object keys sorted.
    private static func roundTrip(_ value: PropertyValue) -> PropertyValue {
        PropertyValue(jsonObject: value.jsonObject)
    }

    @Test(arguments: [
        (PropertyValue.null, PropertyValue.null),
        (.bool(true), .bool(true)),
        (.int(3), .double(3)),
        (.double(2.5), .double(2.5)),
        (.time(MediaTime(seconds: 12.345_6)), .double(12.346)),
        (.string("a"), .string("a")),
        (.size(PixelSize(width: 1920, height: 1080)), .object(["height": .double(1080), "width": .double(1920)])),
        (.array([.int(1), .bool(false)]), .array([.double(1), .bool(false)])),
        (.object(["b": .int(1), "a": .null]), .object(["a": .null, "b": .double(1)])),
    ])
    func encodesValues(value: PropertyValue, expected: PropertyValue) {
        #expect(Self.roundTrip(value) == expected)
    }

    @Test func encodesAnError() {
        let error = PlayerError(.cannotOpen, detail: "http: HTTP 404")
        #expect(Self.roundTrip(.error(error)) == .object([
            "code": .string(error.code.rawValue), "detail": .string("http: HTTP 404"), "message": .string("The file can’t be opened."),
        ]))
    }

    @Test func encodesATrackThroughItsEncodable() {
        let track = PlayerTrack(kind: .audio, number: 2, codec: CodecID(rawValue: "aac"), language: "eng", isDefault: true)
        #expect(Self.roundTrip(.track(track)) == .object([
            "codec": .string("aac"), "isDefault": .bool(true), "isSelected": .bool(false), "kind": .string("audio"),
            "language": .string("eng"), "number": .double(2),
        ]))
    }

    @Test func encodesANodeTypeWithEnglishTitles() {
        let type = PlayerNodeType(
            id: "blur",
            title: "Blur",
            runtime: "mock",
            module: "dev.example.blur",
            graph: .display,
            parameters: [NodeParameter(name: "script", title: "Script", kind: .file(extensions: ["vpy"]), defaultValue: .string(""))],
            files: ["script": ["a.vpy"]]
        )
        let parameter: PropertyObject = [
            "default": .string(""), "extensions": .array([.string("vpy")]), "files": .array([.string("a.vpy")]),
            "kind": .string("file"), "name": .string("script"), "title": .string("Script"),
        ]
        #expect(Self.roundTrip(.nodeType(type)) == .object([
            "addable": .bool(true), "graph": .string("display"), "id": .string("blur"), "module": .string("dev.example.blur"),
            "parameters": .array([.object(parameter)]),
            "runtime": .string("mock"), "title": .string("Blur"),
        ]))
    }

    /// `JSONSerialization` gives every number and bool as `NSNumber`; only `true` and `false` become `.bool`.
    @Test func decodesJSONSerializationObjects() throws {
        let object = try JSONSerialization.jsonObject(with: Data(#"[true, 1, 0, 1.5, "x", null, {"b": 0, "a": false}]"#.utf8))
        #expect(PropertyValue(jsonObject: object) == .array([
            .bool(true), .double(1), .double(0), .double(1.5), .string("x"), .null, .object(["a": .bool(false), "b": .double(0)]),
        ]))
    }

    /// `JSONSerialization` reads this as an `NSDecimalNumber` whose `doubleValue` is one rounding step off.
    @Test func decodesLongDecimalsExactly() throws {
        let object = try JSONSerialization.jsonObject(with: Data("[-0.049243927497272334]".utf8))
        #expect(PropertyValue(jsonObject: object) == .array([.double(-0.049_243_927_497_272_334)]))
    }
}
