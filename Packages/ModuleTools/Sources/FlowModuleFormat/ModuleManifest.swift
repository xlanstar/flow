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
        let fields = Fields(object: object)
        id = try fields.string("id")
        try Self.checkID(id)
        name = try fields.string("name")
        guard !name.isEmpty else { throw .invalidField("name") }
        guard let version = try SemanticVersion(fields.string("version")) else { throw .invalidField("version") }
        self.version = version
        abi = try fields.integer("abi")
        guard abi >= 0 else { throw .invalidField("abi") }
        requires = try fields.strings("requires", in: object) ?? []
        provides = try fields.provides()
        placement = try fields.placement()
        license = try fields.optionalString("license")
        repository = try fields.optionalString("repository").map { text throws(ModuleFormatError) in
            guard let url = URL(string: text), url.scheme == "https", url.host() != nil else { throw .invalidField("repository") }
            return url
        }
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

/// Typed reads of a manifest's JSON object.
private struct Fields {
    let object: [String: Any]

    func string(_ key: String) throws(ModuleFormatError) -> String {
        guard let value = try optionalString(key) else { throw .missingField(key) }
        return value
    }

    func optionalString(_ key: String) throws(ModuleFormatError) -> String? {
        guard let value = object[key] else { return nil }
        guard let string = value as? String else { throw .invalidField(key) }
        return string
    }

    func integer(_ key: String) throws(ModuleFormatError) -> Int {
        guard let value = object[key] else { throw .missingField(key) }
        // JSON `true` bridges to an NSNumber that `as? Int` accepts.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let integer = value as? Int else {
            throw .invalidField(key)
        }
        return integer
    }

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
