import Darwin
import FlowDiagnostics
import FlowModuleABI
package import FlowModuleAPI
package import FlowModuleFormat
import Foundation
import os

/// A module from a `.flowmodule` bundle, called through the C ABI of `flow_module.h`
/// (docs/architecture/modules.md#external-modules). Loads nothing until `activate`; a loaded image stays loaded.
package final class NativeModule: FlowModuleAPI.FlowModule {
    /// Not the module's: its `ExternalModule` carries the id and name from the manifest.
    package static let id = "dev.lanstar.flow.external"
    package static let name = "External"

    private let bundle: ModuleBundle?
    private let capabilities: Set<String>
    private let loading: LoadingRecord?
    private var image: LoadedImage?

    /// No bundle: `activate` throws.
    package convenience init() {
        self.init(bundle: nil)
    }

    /// - Parameters:
    ///   - capabilities: What the host lists in `FlowHost` if this loads the image.
    ///   - loading: Holds the module's id while its code runs in `activate`.
    package init(bundle: ModuleBundle?, capabilities: Set<String> = NativeHost.capabilities, loading: LoadingRecord? = nil) {
        self.bundle = bundle
        self.capabilities = capabilities
        self.loading = loading
    }

    /// Loads the binary on first use (`dlopen`, the newest entry point Flow supports), then lets the module register.
    @MainActor
    package func activate(_ context: ModuleContext) throws {
        guard let bundle else { throw NativeModuleError.noBundle }
        let id = bundle.manifest.id
        loading?.begin(id)
        // Also after a throw: only a crash leaves the record.
        defer { loading?.end() }
        let start = ContinuousClock.now
        let image = try LoadedImage.load(bundle, capabilities: capabilities)
        try image.activate(context)
        self.image = image
        image.host.logger.publish(.default, "activated in \(ContinuousClock.now - start)")
    }

    @MainActor
    package func deactivate() {
        image?.deactivate()
        image = nil
    }
}

/// A module binary loaded into the process, and what its entry point filled in. Kept until the process ends: a
/// module's image cannot be unloaded safely, and its entry point runs once.
@MainActor
package final class LoadedImage {
    /// ABI majors with an adapter, newest first.
    static let abiMajors = [Int(FLOW_MODULE_ABI_MAJOR)]
    /// By the binary's resolved path; a failure after `dlopen` is kept too, as the image stays.
    private static var images: [String: Result<LoadedImage, NativeModuleError>] = [:]

    let host: NativeHost
    let registry: NativeRegistry
    /// `FlowModule.uses`.
    package let uses: Set<String>
    private let module: FlowModuleABI.FlowModule
    /// `retire()` ran: never activated again.
    private var isRetired = false
    /// Activations not deactivated yet, across the players sharing the image.
    private var activations = 0
    /// The host's count on `host.lifetime`, which `releaseLifetime()` gives up once.
    private var holdsLifetime = true

    private init(host: NativeHost, registry: NativeRegistry, uses: Set<String>, module: FlowModuleABI.FlowModule) {
        self.host = host
        self.registry = registry
        self.uses = uses
        self.module = module
    }

    /// The module at `bundle` was retired: an image loaded from its binary is never activated again in this process.
    package static func retire(_ bundle: ModuleBundle) {
        guard case .success(let image) = images[path(of: bundle)] else { return }
        image.retire()
    }

    /// The image of `bundle` if its entry point succeeded, retired or not.
    package static func loaded(_ bundle: ModuleBundle) -> LoadedImage? {
        try? images[path(of: bundle)]?.get()
    }

    /// The registrations Flow refused, as `<id>: <reason>`.
    package var refusals: [String] {
        registry.refusals
    }

    /// Gone once `FlowModule.destroy` ran; `nil` once retired and inactive, when it may be gone already.
    package var lifetime: ModuleLifetime? {
        holdsLifetime ? host.lifetime.takeUnretainedValue() : nil
    }

    private static func path(of bundle: ModuleBundle) -> String {
        bundle.binary.resolvingSymlinksInPath().path(percentEncoded: false)
    }

    static func load(_ bundle: ModuleBundle, capabilities: Set<String>) throws(NativeModuleError) -> LoadedImage {
        let path = path(of: bundle)
        if let image = images[path] {
            let image = try image.get()
            guard !image.isRetired else { throw .retired }
            return image
        }
        // `--module` bundles are not validated as installed ones are.
        guard abiMajors.contains(bundle.manifest.abi) else { throw .unsupportedABI(bundle.manifest.abi) }
        let missing = bundle.manifest.requires.filter { !capabilities.contains($0) }
        guard missing.isEmpty else { throw .missingCapabilities(missing) }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw .unloadable(dlerror().map { String(cString: $0) } ?? "dlopen failed")
        }
        // ModuleBundle checked that it is a directory if it exists.
        let resources = bundle.url.appending(path: "Contents/Resources")
        let host = NativeHost(
            moduleID: bundle.manifest.id,
            capabilities: capabilities,
            resources: FileManager.default.fileExists(atPath: resources.path) ? resources : nil
        )
        let result = Result { () throws(NativeModuleError) in try enter(handle, host: host) }
        images[path] = result
        return try result.get()
    }

    /// Calls the newest entry point Flow supports, once per image.
    private static func enter(_ handle: UnsafeMutableRawPointer, host: NativeHost) throws(NativeModuleError) -> LoadedImage {
        let symbols = abiMajors.map { "flow_module_v\($0)" }
        guard let symbol = symbols.lazy.compactMap({ dlsym(handle, $0) }).first else { throw .noEntryPoint(symbols) }
        let entry = unsafeBitCast(symbol, to: FlowModuleEntry.self)
        var module = FlowModuleABI.FlowModule.empty()
        let (code, message) = withModuleError { entry(host.vtable, &module, $0) }
        guard code == FLOW_OK else { throw .failed(code: code, message: message) }
        guard module.activate != nil else { throw .missingFunction("FlowModule.activate") }
        var uses: Set<String> = []
        if let list = module.uses {
            for index in 0..<Int(module.use_count) {
                uses.insert(list[index].string)
            }
        }
        host.lifetime.takeUnretainedValue().module = module
        let registry = NativeRegistry(
            moduleID: host.moduleID,
            capabilities: host.capabilities,
            uses: uses,
            lifetime: host.lifetime,
            releases: host.releases
        )
        return LoadedImage(host: host, registry: registry, uses: uses, module: module)
    }

    func activate(_ context: ModuleContext) throws(NativeModuleError) {
        host.setStorage(try? context.storage)
        registry.registry = context.components
        registry.vocabulary = context.vocabulary
        let (code, message) = withModuleError { module.activate?(module.ctx, registry.vtable, $0) ?? FLOW_ERROR_FAILED }
        guard code == FLOW_OK else {
            registry.registry = nil
            registry.vocabulary = nil
            throw .failed(code: code, message: message)
        }
        activations += 1
    }

    func deactivate() {
        module.deactivate?(module.ctx)
        registry.registry = nil
        registry.vocabulary = nil
        activations -= 1
        if isRetired, activations == 0 { releaseLifetime() }
    }

    /// Lets `FlowModule.destroy` run once the module is inactive and every factory, object, and reference made from it
    /// is gone.
    private func retire() {
        guard !isRetired else { return }
        isRetired = true
        // Still active through another player in this process: its last `deactivate` lets go.
        if activations == 0 { releaseLifetime() }
    }

    private func releaseLifetime() {
        guard holdsLifetime else { return }
        holdsLifetime = false
        host.lifetime.release()
    }
}
