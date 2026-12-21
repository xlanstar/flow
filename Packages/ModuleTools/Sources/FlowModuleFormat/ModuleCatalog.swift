public import Foundation

/// Community Modules: `community/modules.json`, published as `https://flow.lanstar.dev/modules.json`
/// (docs/architecture/modules.md#community-modules). Each entry pins one version of a module by its download's SHA-256.
/// Keys it does not know are ignored, so the list can gain keys.
///
/// ```json
/// {"modules": [{"id": "com.example.av1", "name": "AV1", "description": "Decodes AV1 with libaom.", "version": "1.0.0",
///   "abi": 0, "url": "https://github.com/example/av1/releases/download/1.0.0/com.example.av1-1.0.0.flowmodule",
///   "sha256": "<64 lowercase hex digits>", "repository": "https://github.com/example/av1", "license": "MIT"}]}
/// ```
public struct ModuleCatalog: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        /// As the manifest's.
        public var id: String
        public var name: String
        /// One sentence for the list.
        public var description: String
        public var version: SemanticVersion
        public var abi: Int
        /// The `.flowmodule` to download, https.
        public var url: URL
        /// Of the `.flowmodule` file, lowercase hex.
        public var sha256: String
        public var repository: URL
        /// SPDX license expression.
        public var license: String

        public init(
            id: String,
            name: String,
            description: String,
            version: SemanticVersion,
            abi: Int,
            url: URL,
            sha256: String,
            repository: URL,
            license: String
        ) {
            self.id = id
            self.name = name
            self.description = description
            self.version = version
            self.abi = abi
            self.url = url
            self.sha256 = sha256
            self.repository = repository
            self.license = license
        }
    }

    /// In the file's order.
    public var modules: [Entry]
    /// Entries left out, as `modules[<index>]: <reason>`; `community/modules.json` must have none.
    public var problems: [String]

    /// Parses the list; an entry that does not check out, or repeats an id, goes into `problems` instead.
    public init(json: Data) throws(ModuleFormatError) {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: json)
        } catch {
            throw .invalidCatalog(error.localizedDescription)
        }
        guard let object = parsed as? [String: Any], let entries = object["modules"] as? [Any] else {
            throw .invalidCatalog(#"not a JSON object with a "modules" list"#)
        }
        modules = []
        problems = []
        var ids: Set<String> = []
        for (index, value) in entries.enumerated() {
            do throws(ModuleFormatError) {
                let entry = try Self.entry(value)
                guard ids.insert(entry.id.lowercased()).inserted else { throw .invalidCatalog("\(entry.id) is listed twice") }
                modules.append(entry)
            } catch {
                problems.append("modules[\(index)]: \(error)")
            }
        }
    }

    private static func entry(_ value: Any) throws(ModuleFormatError) -> Entry {
        guard let object = value as? [String: Any] else { throw .invalidCatalog("not a JSON object") }
        func string(_ key: String) throws(ModuleFormatError) -> String {
            guard let value = object[key] else { throw .invalidCatalog("lacks \(key)") }
            guard let string = value as? String, !string.isEmpty else { throw .invalidCatalog("\(key) is not a non-empty string") }
            return string
        }
        func https(_ key: String) throws(ModuleFormatError) -> URL {
            let text = try string(key)
            guard let url = URL(string: text), url.scheme == "https", url.host() != nil else { throw .invalidCatalog("\(key) is not an https URL") }
            return url
        }
        let id = try string("id")
        try ModuleManifest.checkID(id)
        guard let version = try SemanticVersion(string("version")) else { throw .invalidCatalog("version is not SemVer, e.g. 1.2.0") }
        // JSON `true` bridges to an NSNumber that `as? Int` accepts.
        guard let number = object["abi"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), let abi = object["abi"] as? Int,
              abi >= 0 else { throw .invalidCatalog("abi is not an ABI major, e.g. 0") }
        let sha256 = try string("sha256")
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            throw .invalidCatalog("sha256 is not 64 lowercase hex digits")
        }
        return try Entry(
            id: id,
            name: string("name"),
            description: string("description"),
            version: version,
            abi: abi,
            url: https("url"),
            sha256: sha256,
            repository: https("repository"),
            license: string("license")
        )
    }
}
