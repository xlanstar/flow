/// Why a `.flowmodule` file, bundle, or manifest was rejected. Paths are relative to the bundle.
public enum ModuleFormatError: Error, Sendable, Equatable, CustomStringConvertible {
    /// `Contents/flowmodule.json` is missing, unreadable, or not a JSON object.
    case unreadableManifest(String)
    /// A required key of the manifest, or of the `ModuleCatalog` entry `in` names, is missing.
    case missingField(String, in: String = "flowmodule.json")
    /// A value of the manifest, or of the `ModuleCatalog` entry `in` names, has the wrong type or form.
    case invalidField(String, in: String = "flowmodule.json")
    /// Not a reverse DNS name of one path segment.
    case invalidID(String)
    /// Starts with the first-party prefix `dev.lanstar.flow.`.
    case reservedID(String)
    /// The manifest's `abi` is one the host does not load.
    case unsupportedABI(Int)
    /// `requires` names capabilities the host lacks.
    case missingCapabilities([String])
    /// The bundle's files are not laid out as a `.flowmodule`.
    case invalidLayout(String)
    /// Not an arm64 macOS dylib.
    case invalidBinary(path: String, reason: String)
    /// Built for a newer macOS than the host runs.
    case requiresNewerSystem(path: String, minimum: String)
    /// The binary does not export the entry point of its `abi`, e.g. `flow_module_v0`.
    case missingEntryPoint(String)
    /// A dylib it loads is neither a system library nor `@loader_path/…` inside `Contents/Frameworks/`.
    case invalidDependency(path: String, dependency: String)
    /// Two dylibs of the bundle share an install name.
    case duplicateInstallName(String)
    /// A `.metallib` in `Contents/Resources/` that is not a regular file starting with `MTLB`.
    case invalidMetalLibrary(String)
    /// Unsigned, or the code changed after signing.
    case invalidSignature(path: String, status: Int32)
    /// An archive entry or symlink that would reach outside the bundle.
    case unsafePath(String)
    /// The `.flowmodule` file cannot be read or extracted.
    case invalidArchive(String)
    /// The Community Modules list, or an entry of it, does not check out (`ModuleCatalog`).
    case invalidCatalog(String)

    /// The form of values an author may get wrong.
    private static let formats = [
        "id": "use reverse DNS, e.g. com.example.hello",
        "name": "use a non-empty string",
        "description": "use a non-empty string",
        "abi": "use an ABI major, e.g. 0",
        "license": "use an SPDX license expression, e.g. MIT",
        "url": "use an https URL",
        "sha256": "use 64 lowercase hex digits",
        "version": "use SemVer, e.g. 1.2.0",
        "placement": #"use "first", "last", {"before": "<id>"}, or {"after": "<id>"}"#,
        "repository": "use an https URL",
    ]

    public var description: String {
        switch self {
        case .unreadableManifest(let detail): "unreadable Contents/flowmodule.json: \(detail)"
        case .missingField(let key, let source): "\(source) lacks \(key)"
        case .invalidField(let key, let source): "\(source) has an invalid \(key)\(Self.formats[key].map { ": \($0)" } ?? "")"
        case .invalidID(let id): "invalid module id \(id): use reverse DNS, e.g. com.example.hello (letters, digits, and -, with dots)"
        case .reservedID(let id): "module id \(id) uses the reserved prefix dev.lanstar.flow."
        case .unsupportedABI(let abi): "ABI \(abi) is not supported"
        case .missingCapabilities(let capabilities): "missing capabilities: \(capabilities.joined(separator: ", "))"
        case .invalidLayout(let reason): "invalid bundle: \(reason)"
        case .invalidBinary(let path, let reason): "\(path): \(reason)"
        case .requiresNewerSystem(let path, let minimum): "\(path) requires macOS \(minimum)"
        case .missingEntryPoint(let symbol): "the binary does not export \(symbol)"
        case .invalidDependency(let path, let dependency): "\(path) loads \(dependency)"
        case .duplicateInstallName(let name): "install name \(name) is used twice"
        case .invalidMetalLibrary(let path): "\(path) is not a Metal library"
        case .invalidSignature(let path, let status): "\(path) has no valid signature (\(status))"
        case .unsafePath(let path): "unsafe path \(path)"
        case .invalidArchive(let reason): "invalid archive: \(reason)"
        case .invalidCatalog(let reason): reason
        }
    }
}
