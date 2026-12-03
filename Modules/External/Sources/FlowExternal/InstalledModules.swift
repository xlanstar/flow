import FlowDiagnostics
public import FlowModuleAPI
import FlowModuleFormat
public import Foundation
import os

/// The third-party modules in `Installed Modules/` and those given for one run, as `ExternalModule`s that load when
/// activated (docs/architecture/modules.md#外部模組).
public struct InstalledModules: Sendable {
    /// `Installed Modules/`: `<id>/receipt.json` and `<id>/<version>/`, the bundle.
    public let directory: URL
    private let loading: LoadingRecord

    public init(directory: URL) {
        self.directory = directory
        loading = LoadingRecord(directory: directory)
    }

    /// The active version of each installed module, in the order they were added, then the bundles of `development`,
    /// which replace an installed module with the same id. Reads only manifests; a module that does not read is logged
    /// and left out.
    public func modules(development: [URL] = []) -> [ExternalModule] {
        var bundles = installed()
        for url in development {
            do {
                let bundle = try ModuleBundle(at: url)
                bundles.removeAll { $0.manifest.id == bundle.manifest.id }
                bundles.append(bundle)
            } catch {
                FlowLog.modules.failure(.error, "module \(url.path(percentEncoded: false))", error)
            }
        }
        let loading = loading
        return bundles.map { bundle in
            let manifest = bundle.manifest
            return ExternalModule(
                id: manifest.id,
                name: manifest.name,
                placement: ExternalModule.Placement(manifest.placement),
                make: { NativeModule(bundle: bundle, loading: loading) },
                retire: { LoadedImage.retire(bundle) }
            )
        }
    }

    /// The id of the module a run that ended while loading or activating it left, i.e. the one that crashed Flow;
    /// removes the record.
    public func takeInterruptedLoad() -> String? {
        loading.take()
    }

    private func installed() -> [ModuleBundle] {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        var found: [(bundle: ModuleBundle, added: Date)] = []
        for module in directories {
            let receiptURL = module.appending(path: ModuleReceipt.fileName)
            guard FileManager.default.fileExists(atPath: receiptURL.path(percentEncoded: false)) else { continue }
            do {
                let receipt = try ModuleReceipt(contentsOf: receiptURL)
                // Uninstalled: the receipt keeps only where it came from.
                guard let version = receipt.active else { continue }
                let bundle = try ModuleBundle(at: module.appending(path: version.description, directoryHint: .isDirectory))
                guard bundle.manifest.id == module.lastPathComponent, bundle.manifest.version == version else {
                    throw ModuleReceiptError("manifest \(bundle.manifest.id) \(bundle.manifest.version) does not match the receipt")
                }
                found.append((bundle, receipt.added))
            } catch {
                FlowLog.modules.failure(.error, "installed module \(module.lastPathComponent)", error)
            }
        }
        return found.sorted { ($0.added, $0.bundle.manifest.id) < ($1.added, $1.bundle.manifest.id) }.map(\.bundle)
    }
}

/// `Installed Modules/<id>/receipt.json`. Keys it does not know are ignored.
///
/// ```json
/// {"active": "1.0.0", "added": "2026-01-01T00:00:00Z"}
/// ```
struct ModuleReceipt {
    static let fileName = "receipt.json"

    /// The version Flow loads, in `<id>/<version>/`; `nil` once uninstalled.
    var active: SemanticVersion?
    /// When it was first installed; installed modules are listed in this order.
    var added: Date

    init(contentsOf url: URL) throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        guard let fields = object as? [String: Any] else { throw ModuleReceiptError("not a JSON object") }
        if let text = fields["active"] {
            guard let text = text as? String, let version = SemanticVersion(text) else { throw ModuleReceiptError("invalid active") }
            active = version
        }
        if let text = fields["added"] {
            guard let text = text as? String, let date = try? Date(text, strategy: .iso8601) else { throw ModuleReceiptError("invalid added") }
            added = date
        } else {
            added = .distantPast
        }
    }
}

struct ModuleReceiptError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

extension ExternalModule.Placement {
    init(_ placement: ModuleManifest.Placement) {
        self = switch placement {
        case .first: .first
        case .last: .last
        case .before(let id): .before(id)
        case .after(let id): .after(id)
        }
    }
}
