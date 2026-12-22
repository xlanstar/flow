public import Foundation

/// `Contents/flowmodule.json`: what Flow knows of a module without loading its code. Keys it does not know are
/// ignored, so manifests can gain keys.
///
/// ```json
/// {"id": "com.example.av1", "name": "AV1", "version": "1.0.0", "abi": 0, "requires": ["video.decoder"],
///  "provides": {"codecs": ["av1"]}, "placement": {"before": "dev.lanstar.flow.dav1d"}, "license": "MIT",
///  "repository": "https://github.com/example/av1"}
/// ```
public struct ModuleManifest: Sendable, Equatable {
    /// Where the module goes in the preference order, relative to module ids; as `ExternalModule.Placement`.
    public enum Placement: Sendable, Equatable {
        case first
        case last
        case before(String)
        case after(String)
    }

    /// Components the module registers, so Flow can tell what it adds before loading it.
    public struct Provides: Sendable, Equatable {
        /// FFmpeg codec names its decoders handle.
        public var codecs: [String]
        /// URL schemes its media sources open.
        public var schemes: [String]
        /// `RuntimeID`s of its runtimes.
        public var runtimes: [String]

        public init(codecs: [String] = [], schemes: [String] = [], runtimes: [String] = []) {
            self.codecs = codecs
            self.schemes = schemes
            self.runtimes = runtimes
        }
    }

    /// The manifest's path in a bundle.
    public static let path = "Contents/flowmodule.json"
    /// Reserved for first-party modules.
    public static let firstPartyPrefix = "dev.lanstar.flow."

    /// Reverse DNS, e.g. `com.example.av1`; also the module's directory name.
    public var id: String
    public var name: String
    public var version: SemanticVersion
    /// `FLOW_MODULE_ABI_MAJOR` of the binary's entry point.
    public var abi: Int
    /// Capabilities Flow must have (`FLOW_CAP_*`).
    public var requires: [String]
    public var provides: Provides
    public var placement: Placement
    /// SPDX license expression.
    public var license: String?
    public var repository: URL?

    /// Parses and checks a manifest's JSON.
    public init(json: Data) throws(ModuleFormatError) {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: json)
        } catch {
            throw .unreadableManifest(error.localizedDescription)
        }
        guard let object = parsed as? [String: Any] else { throw .unreadableManifest("not a JSON object") }
        let fields = JSONFields(object: object, source: "flowmodule.json")
        id = try fields.id()
        name = try fields.string("name")
        version = try fields.version()
        abi = try fields.abi()
        requires = try fields.strings("requires", in: object) ?? []
        provides = try fields.provides()
        placement = try fields.placement()
        license = try fields.optionalString("license")
        repository = object["repository"] == nil ? nil : try fields.https("repository")
    }

    /// Reads `Contents/flowmodule.json` of the bundle at `bundle`.
    public init(bundle: URL) throws(ModuleFormatError) {
        let data: Data
        do {
            data = try Data(contentsOf: bundle.appending(path: Self.path))
        } catch {
            throw .unreadableManifest(error.localizedDescription)
        }
        try self.init(json: data)
    }

    /// Throws unless `id` is reverse DNS (two or more labels of ASCII letters, digits, and `-`), and so one path
    /// segment, and outside the first-party prefix. The prefix is compared ignoring case, as APFS compares names.
    public static func checkID(_ id: String) throws(ModuleFormatError) {
        // By hand rather than a Regex, which compiles on every call.
        let labels = id.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard id.utf8.count <= 255, labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(SemanticVersion.isIdentifierByte) })
        else { throw .invalidID(id) }
        guard !id.lowercased().hasPrefix(firstPartyPrefix) else { throw .reservedID(id) }
    }
}

/// Typed reads of the JSON object of a manifest or of a `ModuleCatalog` entry.
struct JSONFields {
    let object: [String: Any]
    /// What errors call the object.
    let source: String

    /// A non-empty string.
    func string(_ key: String) throws(ModuleFormatError) -> String {
        guard let value = try optionalString(key) else { throw .missingField(key, in: source) }
        guard !value.isEmpty else { throw invalid(key) }
        return value
    }

    func optionalString(_ key: String) throws(ModuleFormatError) -> String? {
        guard let value = object[key] else { return nil }
        guard let string = value as? String else { throw invalid(key) }
        return string
    }

    func https(_ key: String) throws(ModuleFormatError) -> URL {
        guard let url = try URL(string: string(key)), url.scheme == "https", url.host() != nil else { throw invalid(key) }
        return url
    }

    func id() throws(ModuleFormatError) -> String {
        let id = try string("id")
        try ModuleManifest.checkID(id)
        return id
    }

    func version() throws(ModuleFormatError) -> SemanticVersion {
        guard let version = try SemanticVersion(string("version")) else { throw invalid("version") }
        return version
    }

    func abi() throws(ModuleFormatError) -> Int {
        guard let value = object["abi"] else { throw .missingField("abi", in: source) }
        // JSON `true` bridges to an NSNumber that `as? Int` accepts.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let abi = value as? Int, abi >= 0 else {
            throw invalid("abi")
        }
        return abi
    }

    func invalid(_ key: String) -> ModuleFormatError {
        .invalidField(key, in: source)
    }
}

/// A manifest's other keys.
private extension JSONFields {
    /// A list of non-empty strings at `key` of `object`, this one or a nested one.
    func strings(_ key: String, in object: [String: Any]) throws(ModuleFormatError) -> [String]? {
        guard let value = object[key] else { return nil }
        guard let strings = value as? [String], !strings.contains(where: \.isEmpty) else { throw .invalidField(key) }
        return strings
    }

    func provides() throws(ModuleFormatError) -> ModuleManifest.Provides {
        guard let value = object["provides"] else { return ModuleManifest.Provides() }
        guard let provides = value as? [String: Any] else { throw .invalidField("provides") }
        return try ModuleManifest.Provides(
            codecs: strings("codecs", in: provides) ?? [],
            schemes: strings("schemes", in: provides) ?? [],
            runtimes: strings("runtimes", in: provides) ?? []
        )
    }

    /// `"first"`, `"last"`, `{"before": id}`, or `{"after": id}`.
    func placement() throws(ModuleFormatError) -> ModuleManifest.Placement {
        guard let value = object["placement"] else { return .last }
        if let name = value as? String {
            switch name {
            case "first": return .first
            case "last": return .last
            default: throw .invalidField("placement")
            }
        }
        if let relative = value as? [String: Any], relative.count == 1 {
            if let id = relative["before"] as? String, !id.isEmpty { return .before(id) }
            if let id = relative["after"] as? String, !id.isEmpty { return .after(id) }
        }
        throw .invalidField("placement")
    }
}
