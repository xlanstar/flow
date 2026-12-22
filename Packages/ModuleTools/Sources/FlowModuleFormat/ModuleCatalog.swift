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

        init(_ value: Any) throws(ModuleFormatError) {
            guard let object = value as? [String: Any] else { throw .invalidCatalog("not a JSON object") }
            let fields = JSONFields(object: object, source: "the entry")
            id = try fields.id()
            name = try fields.string("name")
            description = try fields.string("description")
            version = try fields.version()
            abi = try fields.abi()
            url = try fields.https("url")
            sha256 = try fields.string("sha256")
            guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
                throw fields.invalid("sha256")
            }
            repository = try fields.https("repository")
            license = try fields.string("license")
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
                let entry = try Entry(value)
                guard ids.insert(entry.id.lowercased()).inserted else { throw .invalidCatalog("\(entry.id) is listed twice") }
                modules.append(entry)
            } catch {
                problems.append("modules[\(index)]: \(error)")
            }
        }
    }
}
