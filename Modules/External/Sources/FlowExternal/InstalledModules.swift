import FlowDiagnostics
public import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
public import Foundation
import os

/// The third-party modules in `Installed Modules/` and those given for one run, as `ExternalModule`s that load when
/// activated (docs/architecture/modules.md#external-modules).
public struct InstalledModules: Sendable {
    /// `Installed Modules/`: `<id>/receipt.json` and `<id>/<version>/`, the bundle.
    public let directory: URL
    private let loading: LoadingRecord
    private let launch: LaunchRecord

    public init(directory: URL) {
        self.directory = directory
        loading = LoadingRecord(directory: directory)
        launch = LaunchRecord(installed: directory)
    }

    /// The active version of each installed module, in the order they were added, then the bundles of `development`,
    /// which replace an installed module with the same id. Reads only manifests; a module that does not read is logged
    /// and left out.
    public func modules(development: [URL] = []) -> [ExternalModule] {
        var bundles = installed()
        for url in development {
            do {
                let bundle = try ModuleBundle(at: url)
                bundles.removeAll { $0.bundle.manifest.id == bundle.manifest.id }
                bundles.append((bundle, PlayerModule.developmentSource))
            } catch {
                FlowLog.modules.failure(.error, "module \(url.path(percentEncoded: false))", error)
            }
        }
        return bundles.map { module($0.bundle, source: $0.source) }
    }

    /// The module of `bundle`, which loads when activated.
    func module(_ bundle: ModuleBundle, source: String?) -> ExternalModule {
        let manifest = bundle.manifest
        let loading = loading
        return ExternalModule(
            id: manifest.id,
            name: manifest.name,
            version: manifest.version.description,
            source: source,
            placement: ModulePlacement(manifest.placement),
            make: { NativeModule(bundle: bundle, loading: loading) },
            retire: { LoadedImage.retire(bundle) }
        )
    }

    /// The id of the module a run that ended while loading or activating it left, i.e. the one that crashed Flow;
    /// removes the record.
    public func takeInterruptedLoad() -> String? {
        loading.take()
    }

    /// How long after launch a crash counts for `beginLaunch()`.
    public static let launchWindow = LaunchRecord.window

    /// Records this launch until `endLaunch()`; returns how many launches in a row before it crashed within
    /// `launchWindow` (docs/architecture/modules.md#recovery).
    public func beginLaunch() -> Int {
        launch.begin()
    }

    /// `launchWindow` has passed since `beginLaunch()`, or Flow is quitting.
    public func endLaunch() {
        launch.end()
    }

    /// The installed modules, in the order of `callStackTrees` (crashes' `MXCallStackTree.jsonRepresentation()`) and each
    /// once, with an image among the top frames of a crashed thread above the first in Flow's own code
    /// (docs/architecture/modules.md#recovery). An image more than one module ships tells none.
    public func crashedModules(_ callStackTrees: [Data]) -> [(id: String, name: String)] {
        crashedModules(callStackTrees, executable: CrashedThread.flowImage)
    }

    /// `executable`: the `binaryName` of Flow's code.
    func crashedModules(_ callStackTrees: [Data], executable: String?) -> [(id: String, name: String)] {
        var images: [UUID: [ModuleManifest]] = [:]
        for module in installed() {
            for uuid in module.bundle.imageUUIDs() {
                images[uuid, default: []].append(module.bundle.manifest)
            }
        }
        var crashed: [(id: String, name: String)] = []
        for tree in callStackTrees {
            let owners = CrashedThread.topImages(in: tree, above: executable).lazy.compactMap { images[$0] }
            guard let manifest = owners.first(where: { $0.count == 1 })?.first,
                  !crashed.contains(where: { $0.id == manifest.id })
            else { continue }
            crashed.append((manifest.id, manifest.name))
        }
        return crashed
    }

    /// At launch: removes what runs that ended left in `.staging/` (installs not finished, and versions replaced by
    /// the same one), and each module's versions other than the active one, which the last run may have had loaded.
    /// Another Flow running now keeps its own.
    public func removeLeftovers() {
        let entries = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let pid = entry.lastPathComponent.split(separator: "-", maxSplits: 1).first.flatMap { pid_t($0) }
            guard !(pid.map(LoadingRecord.isRunning) ?? false) else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
        for (id, receipt) in receipts() {
            let module = folder(of: id)
            for version in subdirectories(of: module) where version.lastPathComponent != receipt.active?.description {
                do {
                    try FileManager.default.removeItem(at: version)
                } catch {
                    FlowLog.modules.failure(.error, "removing \(module.lastPathComponent) \(version.lastPathComponent)", error)
                }
            }
        }
    }

    /// The receipts that read, of modules installed and uninstalled, sorted by id; one that does not read is logged.
    func receipts() -> [(id: String, receipt: ModuleReceipt)] {
        subdirectories(of: directory).compactMap { module in
            let url = module.appending(path: ModuleReceipt.fileName)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
            do {
                return try (module.lastPathComponent, ModuleReceipt(contentsOf: url))
            } catch {
                FlowLog.modules.failure(.error, "receipt of \(module.lastPathComponent)", error)
                return nil
            }
        }.sorted { $0.id < $1.id }
    }

    /// `.staging/`, where `ExternalModuleInstaller` extracts modules: on the same volume, so installing is a rename.
    var staging: URL {
        directory.appending(path: ".staging", directoryHint: .isDirectory)
    }

    /// A new `.staging/<pid>-<uuid>.bundle/`, which `removeLeftovers()` leaves while this process runs. A directory name
    /// with an extension makes the system assess the code in it as a bundle's, Resources included, as at `<id>/<version>/`.
    func stagingEntry(_ id: UUID = UUID()) -> URL {
        staging.appending(path: "\(getpid())-\(id.uuidString).bundle", directoryHint: .isDirectory)
    }

    /// `<id>/`.
    func folder(of id: String) -> URL {
        directory.appending(path: id, directoryHint: .isDirectory)
    }

    private func installed() -> [(bundle: ModuleBundle, source: String?)] {
        var found: [(bundle: ModuleBundle, receipt: ModuleReceipt)] = []
        // Uninstalled: the receipt keeps only where it came from.
        for (id, receipt) in receipts() {
            guard let version = receipt.active else { continue }
            do {
                let bundle = try ModuleBundle(at: folder(of: id).appending(path: version.description, directoryHint: .isDirectory))
                guard bundle.manifest.id == id, bundle.manifest.version == version else {
                    throw ModuleReceiptError("manifest \(bundle.manifest.id) \(bundle.manifest.version) does not match the receipt")
                }
                found.append((bundle, receipt))
            } catch {
                FlowLog.modules.failure(.error, "installed module \(id)", error)
            }
        }
        let key = { (module: (bundle: ModuleBundle, receipt: ModuleReceipt)) in (module.receipt.added ?? .distantPast, module.bundle.manifest.id) }
        return found.sorted { key($0) < key($1) }.map { ($0.bundle, $0.receipt.source) }
    }

    /// The directories in `url` but hidden ones.
    private func subdirectories(of url: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    }
}

/// `Installed Modules/<id>/receipt.json`. Keys it does not know are ignored.
///
/// ```json
/// {"active": "1.0.0", "source": "file", "sha256": "…", "added": "2026-01-01T00:00:00Z"}
/// ```
struct ModuleReceipt {
    static let fileName = "receipt.json"

    /// The version Flow loads, in `<id>/<version>/`; `nil` once uninstalled.
    var active: SemanticVersion?
    /// Where it came from, as `PlayerModule.source`; kept after uninstalling.
    var source: String?
    /// Of the `.flowmodule` file the active version came from, lowercase hex.
    var sha256: String?
    /// When it was installed, kept through upgrades; installed modules are listed in this order.
    var added: Date?

    init(active: SemanticVersion? = nil, source: String?, sha256: String? = nil, added: Date? = nil) {
        self.active = active
        self.source = source
        self.sha256 = sha256
        self.added = added
    }

    init(contentsOf url: URL) throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let fields = object as? [String: Any] else { throw ModuleReceiptError("not a JSON object") }
        if let text = fields["active"] {
            guard let text = text as? String, let version = SemanticVersion(text) else { throw ModuleReceiptError("invalid active") }
            active = version
        }
        source = fields["source"] as? String
        sha256 = fields["sha256"] as? String
        if let text = fields["added"] {
            guard let text = text as? String, let date = try? Date(text, strategy: .iso8601) else { throw ModuleReceiptError("invalid added") }
            added = date
        }
    }

    func write(to url: URL) throws {
        var fields: [String: Any] = [:]
        fields["active"] = active?.description
        fields["source"] = source
        fields["sha256"] = sha256
        fields["added"] = added?.formatted(.iso8601)
        try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }
}

struct ModuleReceiptError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

extension ModulePlacement {
    init(_ placement: ModuleManifest.Placement) {
        self = switch placement {
        case .first: .first
        case .last: .last
        case .before(let id): .before(id)
        case .after(let id): .after(id)
        }
    }
}
