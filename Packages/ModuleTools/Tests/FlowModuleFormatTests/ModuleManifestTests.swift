import FlowModuleFormat
import Foundation
import Testing

struct ModuleManifestTests {
    let required: [String: Any] = ["id": "com.example.av1", "name": "AV1", "version": "1.2.3", "abi": 0]

    private func manifest(_ object: [String: Any]) throws(ModuleFormatError) -> ModuleManifest {
        // swiftlint:disable:next force_try - The test's objects are always valid JSON.
        try ModuleManifest(json: try! JSONSerialization.data(withJSONObject: object))
    }

    private func manifest(adding key: String, _ value: Any) throws(ModuleFormatError) -> ModuleManifest {
        var object = required
        object[key] = value
        return try manifest(object)
    }

    @Test func readsEveryKey() throws {
        let read = try ModuleManifest(json: Data("""
        {"id": "com.example.av1", "name": "AV1", "version": "1.2.3-beta.1+build.5", "abi": 0,
         "requires": ["video.decoder"], "provides": {"codecs": ["av1"], "schemes": ["smb"], "runtimes": ["example"]},
         "placement": {"before": "dev.lanstar.flow.dav1d"}, "license": "MIT", "repository": "https://github.com/example/av1",
         "future": {"key": 1}}
        """.utf8))
        #expect(read.id == "com.example.av1")
        #expect(read.name == "AV1")
        #expect(read.version.description == "1.2.3-beta.1+build.5")
        #expect(read.abi == 0)
        #expect(read.requires == ["video.decoder"])
        #expect(read.provides == ModuleManifest.Provides(codecs: ["av1"], schemes: ["smb"], runtimes: ["example"]))
        #expect(read.placement == .before("dev.lanstar.flow.dav1d"))
        #expect(read.license == "MIT")
        #expect(read.repository == URL(string: "https://github.com/example/av1"))
    }

    @Test func optionalKeysDefault() throws {
        let read = try manifest(required)
        #expect(read.requires.isEmpty)
        #expect(read.provides == ModuleManifest.Provides())
        #expect(read.placement == .last)
        #expect(read.license == nil)
        #expect(read.repository == nil)
    }

    @Test(arguments: ["id", "name", "version", "abi"])
    func requiresKey(_ key: String) {
        var object = required
        object[key] = nil
        #expect(throws: ModuleFormatError.missingField(key)) { try manifest(object) }
    }

    @Test(arguments: [
        ("first", ModuleManifest.Placement.first),
        ("last", .last),
    ])
    func placementByName(_ name: String, _ placement: ModuleManifest.Placement) throws {
        #expect(try manifest(adding: "placement", name).placement == placement)
    }

    @Test func placementAfter() throws {
        #expect(try manifest(adding: "placement", ["after": "com.example.other"]).placement == .after("com.example.other"))
    }

    @Test(arguments: [
        ("id", ""),
        ("name", ""),
        ("version", "1.0"),
        ("version", "v1.0.0"),
        ("version", "01.0.0"),
        ("abi", true),
        ("abi", -1),
        ("abi", "0"),
        ("abi", 0.5),
        ("requires", [""]),
        ("requires", "video.decoder"),
        ("provides", ["codecs"]),
        ("placement", "middle"),
        ("placement", ["before": ""]),
        ("placement", ["before": "a.b", "after": "c.d"]),
        ("license", 1),
        ("repository", "http://github.com/example/av1"),
        ("repository", "github.com/example/av1"),
    ] as [(String, any Sendable)])
    func rejectsInvalidValue(_ key: String, _ value: any Sendable) {
        #expect(throws: ModuleFormatError.invalidField(key)) { try manifest(adding: key, value) }
    }

    @Test func rejectsNestedInvalidValue() {
        #expect(throws: ModuleFormatError.invalidField("codecs")) { try manifest(adding: "provides", ["codecs": [1]]) }
    }

    @Test(arguments: ["", "[]", "{", "\"text\""])
    func rejectsNonObject(_ json: String) {
        #expect {
            try ModuleManifest(json: Data(json.utf8))
        } throws: { error in
            if case ModuleFormatError.unreadableManifest = error { true } else { false }
        }
    }

    @Test(arguments: ["com.example.av1", "io.github.user.my-module", "Com.Example.X2"])
    func acceptsID(_ id: String) throws {
        try ModuleManifest.checkID(id)
    }

    @Test(arguments: [
        "example", "", ".", "..", "com..example", ".com.example", "com.example.", "com/example.x", "../com.example",
        "com.example x", "com.exämple", String(repeating: "a.", count: 128) + "a",
    ])
    func rejectsID(_ id: String) {
        #expect(throws: ModuleFormatError.invalidID(id)) { try ModuleManifest.checkID(id) }
    }

    @Test(arguments: ["dev.lanstar.flow.ffmpeg", "Dev.Lanstar.Flow.X"])
    func rejectsFirstPartyID(_ id: String) {
        #expect(throws: ModuleFormatError.reservedID(id)) { try ModuleManifest.checkID(id) }
    }

    /// `checkID` parses by hand: it accepts what the documented pattern matches, on random strings.
    @Test func checksIDAsThePattern() {
        var random = SplitMix64(seed: 2)
        for _ in 0..<20_000 {
            let id = random.string(["a", "Z0", "-", "", "_", "é", "a\u{301}", "/"], separators: [".", "", "-"], count: 6)
            let matches = id.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil
            #expect(((try? ModuleManifest.checkID(id)) != nil) == matches, "\(id)")
        }
    }
}

/// Deterministic random strings for comparing parsers with their patterns.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// 1 to `count` of `parts`, each but the first after one of `separators`.
    mutating func string(_ parts: [String], separators: [String], count: Int) -> String {
        (0..<Int.random(in: 1...count, using: &self)).map { index in
            (index == 0 ? "" : separators.randomElement(using: &self) ?? "") + (parts.randomElement(using: &self) ?? "")
        }.joined()
    }
}

struct SemanticVersionTests {
    @Test(arguments: [
        "0.0.0", "1.2.3", "10.20.30", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-0.3.7", "1.0.0-x-y.7.z.92", "1.0.0+20130313144700",
        "1.0.0-beta+exp.sha.5114f85", "1.0.0-99999999999999999999", "1.0.0-0a.-.00a", "1.0.0+001.-",
    ])
    func parses(_ text: String) throws {
        let version = try #require(SemanticVersion(text))
        #expect(version.description == text)
    }

    @Test func splitsParts() throws {
        let version = try #require(SemanticVersion("1.22.333-rc.1+b.2"))
        #expect(version.major == 1)
        #expect(version.minor == 22)
        #expect(version.patch == 333)
        #expect(version.prerelease == "rc.1")
        #expect(version.build == "b.2")
    }

    @Test(arguments: [
        "", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "v1.2.3", "1.2.3-", "1.2.3-01", "1.2.3+", "1.2.3-a..b",
        " 1.2.3", "1.2.3 ", "١.٢.٣", "99999999999999999999.0.0", "1.2.3+a+b", "1.2.3-a\u{301}", "1.2.3-ａ", "1.2.3-a.",
    ])
    func rejects(_ text: String) {
        #expect(SemanticVersion(text) == nil)
    }

    /// semver.org's example of precedence, each before the next.
    @Test func ordersByPrecedence() throws {
        let versions = try [
            "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1",
            "1.0.0", "1.0.1", "1.1.0", "2.0.0",
        ].map { try #require(SemanticVersion($0)) }
        for (index, version) in versions.enumerated() {
            #expect(versions[..<index].allSatisfy { $0.precedes(version) && !version.precedes($0) })
            #expect(!version.precedes(version))
        }
        #expect(try !#require(SemanticVersion("1.0.0+a")).precedes(#require(SemanticVersion("1.0.0+b"))))
    }

    /// The parser is by hand: it accepts what semver.org's pattern matches, with the same parts, on random strings.
    @Test func parsesAsSemVerPattern() {
        let pattern = #/
            (0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)
            (?:-((?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?
            (?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?
        /#
        var random = SplitMix64(seed: 1)
        let numbers = ["0", "1", "12", "0", "1", "12", "00", "01", "99999999999999999999", "a", ""]
        let identifiers = ["0", "1", "00", "01", "a", "Z-", "0a", "-", "", "é", "a\u{301}", " "]
        for _ in 0..<20_000 {
            var text = random.string(numbers, separators: [".", ".", ".", ".", ".", "-"], count: 4)
            if Bool.random(using: &random) { text += "-" + random.string(identifiers, separators: [".", ".", "-", "+"], count: 3) }
            if Bool.random(using: &random) { text += "+" + random.string(identifiers, separators: [".", ".", "+"], count: 3) }
            let match = text.wholeMatch(of: pattern)
            let expected = match.flatMap { match in
                Int(match.output.1).flatMap { major in Int(match.output.2).flatMap { minor in Int(match.output.3).map { patch in
                    "\(major) \(minor) \(patch) \(match.output.4 ?? "") \(match.output.5 ?? "")"
                } } }
            }
            let parsed = SemanticVersion(text).map { "\($0.major) \($0.minor) \($0.patch) \($0.prerelease) \($0.build)" }
            #expect(parsed == expected, "\(text)")
        }
    }
}
