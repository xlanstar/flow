public import AppKit
public import FlowComponents
import FlowController
import FlowDiagnostics
public import FlowEngine
import FlowExternal
public import FlowModuleAPI
public import FlowModuleHost
public import FlowModuleUI
public import FlowPlayerAPI
import FlowSettings
public import FlowSettingsAPI
import FlowUserShaders
public import Foundation
import os

/// A complete player assembled from `FlowModules`: component store, controller, module host, session, and settings
/// files.
///
/// ```swift
/// let player = try FlowPlayer(vocabulary: .flowUI)
/// let view = player.makeVideoView()!      // put it in a window
/// Task.immediate { try await player.attach(view) }
/// try await player.api.execute(.load, LoadRequest(url))   // waits for the attach in progress
/// await player.shutdown()                 // before releasing
/// ```
@MainActor
public final class FlowPlayer {
    /// Commands and properties (docs/architecture/player-api.md); the only way to control playback.
    public var api: any PlayerAPI { controller }
    /// The user's settings files (docs/settings.md); `nil` for players Benchmarks make, which read none.
    public var settings: (any UserSettings)? { settingsFile }
    /// The views modules registered (docs/architecture/modules.md#module-ui); observable.
    public var moduleViews: any ModuleViewCatalog { viewStore }
    /// Installs and uninstalls third-party modules (docs/architecture/modules.md#installation); `nil` for players Benchmarks
    /// make.
    public var moduleInstaller: (any ModuleInstaller)? { installer }
    /// Crashes of past runs to tell the user about, each once (docs/architecture/modules.md#recovery); for one task to
    /// iterate. Ends at `shutdown()`.
    public var crashNotices: AsyncStream<CrashNotice> { crashNoticeStream.stream }

    private let store: ComponentStore
    private let controller: PlayerController
    private let host: ModuleHost
    private let session: PlayerSession
    private let settingsFile: SettingsFile?
    /// Registers and publishes `modules.list` and `modules.disabled`.
    private let moduleVocabulary: VocabularyRegistrar
    private let viewStore: ModuleViewStore
    /// Of the external modules added, for `modules.list`; an upgrade keeps the loaded version's.
    private var placements: [String: ModulePlacement]
    private var installer: FlowModuleInstaller?
    private let crashNoticeStream = AsyncStream.makeStream(of: CrashNotice.self)
    /// Ends this launch's record once `InstalledModules.launchWindow` has passed; `nil` for players Benchmarks make.
    private let installedModules: InstalledModules?
    private var launchTimer: Task<Void, Never>?
    private var crashReports: CrashReports?
    private var disabledObserver: ObserverToken?
    private var nodeTypesObserver: ObserverToken?

    /// Applies the user's settings files, then activates `FlowModules.all` and the external modules in order but those
    /// `modules.disabled` turns off (docs/architecture/modules.md#enabling-and-disabling). A module that fails is left out; throws
    /// if no module provides a `ComponentKind.required` kind, e.g. a display runtime without a Metal 4 GPU.
    ///
    /// - Parameters:
    ///   - vocabulary: The frontend's properties and default bindings, registered under the `frontend` owner.
    ///   - settingsDirectory: Where `settings.json` and `input.conf` are, read now and whenever they change; default
    ///     `~/.config/flow`.
    ///   - safeMode: Adds no external module and leaves `modules.disabled` alone, to recover from one that crashes at
    ///     launch (docs/architecture/modules.md#external-modules).
    // Untyped: `ModuleHostError` is a kernel type, which the app does not see.
    public convenience init(
        vocabulary: FrontendVocabulary = FrontendVocabulary(),
        settingsDirectory: URL? = nil,
        safeMode: Bool = false
    ) throws {
        var configuration = EngineConfiguration()
        configuration.subtitleLanguages = Locale.preferredLanguages
        try self.init(
            modules: FlowModules.all,
            external: safeMode ? [] : FlowModules.external(),
            interruptedLoad: safeMode ? nil : FlowModules.takeInterruptedLoad(),
            launchCrashes: FlowModules.beginLaunch(),
            safeMode: safeMode,
            vocabulary: vocabulary,
            configuration: configuration,
            required: ComponentKind.required,
            settingsDirectory: settingsDirectory ?? SettingsFile.defaultDirectory,
            moduleStorageDirectory: Self.moduleStorageDirectory,
            installedDirectory: FlowModules.installedDirectory
        )
        startCrashReports()
    }

    /// Where `ModuleContext.storage` keeps each module's files (docs/settings.md#locations).
    static let moduleStorageDirectory = URL.applicationSupportDirectory.appending(
        path: "dev.lanstar.flow/Modules",
        directoryHint: .isDirectory
    )

    /// Activates `modules` in order; reads no settings files, and modules have no `ModuleContext.storage`.
    /// - Throws: `.missingComponents` if no active module provides a kind in `required`.
    @_spi(Benchmark) public convenience init(
        modules: [ModuleEntry],
        vocabulary: FrontendVocabulary = FrontendVocabulary(),
        configuration: EngineConfiguration = EngineConfiguration(),
        required: [ComponentKind] = ComponentKind.required
    ) throws(ModuleHostError) {
        try self.init(
            modules: modules,
            external: [],
            safeMode: false,
            vocabulary: vocabulary,
            configuration: configuration,
            required: required,
            settingsDirectory: nil
        )
    }

    /// `external` modules go after `modules` unless placed elsewhere, none in `safeMode`; `interruptedLoad` is added to
    /// `modules.disabled`; `launchCrashes`, the launches in a row that crashed soon after starting, may offer safe mode;
    /// without `settingsDirectory`, reads no settings files; without `moduleStorageDirectory`, modules have no
    /// `ModuleContext.storage`; without `installedDirectory`, `Installed Modules/`, there is no `moduleInstaller`, and
    /// this launch's record is not ended.
    init(
        modules: [ModuleEntry],
        external: [ExternalModule],
        interruptedLoad: String? = nil,
        launchCrashes: Int = 0,
        safeMode: Bool,
        vocabulary: FrontendVocabulary,
        configuration: EngineConfiguration,
        required: [ComponentKind],
        settingsDirectory: URL?,
        moduleStorageDirectory: URL? = nil,
        installedDirectory: URL? = nil
    ) throws(ModuleHostError) {
        let store = ComponentStore()
        let controller = PlayerController(vocabulary: vocabulary)
        let moduleVocabulary = controller.makeRegistrar(owner: "modules")
        do {
            for descriptor in PropertyDescriptor.modules {
                try moduleVocabulary.register(descriptor)
            }
        } catch {
            preconditionFailure("A new registrar is never revoked, and the module properties are not built in: \(error)")
        }
        // Synchronous, before the modules: `modules.disabled` decides which start, and the first file plays with the
        // user's settings.
        let settingsFile = Self.startSettings(in: settingsDirectory, moduleStorage: moduleStorageDirectory, sink: controller)
        if let interruptedLoad { Self.disable(interruptedLoad, settings: settingsFile, player: controller) }
        // Each module's properties, commands, and views go with its components (docs/architecture/modules.md#module-api).
        let vocabulary: VocabularyProvider = { registrar in
            let vocabulary = controller.makeRegistrar(owner: registrar.owner.id)
            registrar.onRevoke(vocabulary.revoke)
            return vocabulary
        }
        let viewStore = ModuleViewStore { store.owners.map(\.id) }
        let views: RegistryProvider = { registrar in
            let views = viewStore.makeRegistrar(owner: registrar.owner.id)
            registrar.onRevoke(views.revoke)
            return views
        }
        let registries = moduleStorageDirectory.map { [views, ModuleDirectoryStorage.provider(root: $0)] } ?? [views]
        let host = ModuleHost(
            entries: modules,
            store: store,
            player: controller,
            vocabulary: vocabulary,
            required: required,
            registries: registries,
            disabled: Set(controller.value(of: .modulesDisabled))
        )
        // Before `activateAll()`, so a disabled one can stand in for a missing required kind; it activates them after
        // the built-in modules. Safe mode leaves `modules.disabled` alone: the next normal launch starts the same modules.
        for module in safeMode ? [] : external {
            Self.add(module, to: host)
        }
        host.activateAll()
        let missing = store.missing(required)
        guard missing.isEmpty else {
            throw Self.abandon(missing: missing, host: host, settings: settingsFile, installedDirectory: installedDirectory)
        }
        self.store = store
        self.controller = controller
        self.host = host
        self.settingsFile = settingsFile
        self.moduleVocabulary = moduleVocabulary
        self.viewStore = viewStore
        installedModules = installedDirectory.map(InstalledModules.init)
        placements = Dictionary(external.map { ($0.id, $0.placement) }) { first, _ in first }
        let session = PlayerSession(store: store, player: controller, configuration: configuration)
        self.session = session
        viewStore.publishNodeTypes = { [weak session] in session?.publishNodeTypes() }
        moduleStateChanged()
        installer = installedModules.map { makeInstaller(installed: $0, storage: moduleStorageDirectory, safeMode: safeMode) }
        noteLaunch(crashes: launchCrashes, interruptedLoad: interruptedLoad, offersSafeMode: !safeMode && !external.isEmpty)
        disabledObserver = controller.observe(.modulesDisabled) { [weak self] in self?.applyDisabled(Set($0)) }
        // Types can come and go apart from module state, e.g. through a registrar a module kept.
        nodeTypesObserver = controller.observe(.renderNodeTypes) { [weak self] _ in self?.settingsFile?.revalidate() }
    }

    /// Registers `owner`'s commands and properties whose handlers need the frontend, which `FrontendVocabulary` cannot
    /// hold, e.g. `playlist-next` opening a file through the app's playback history.
    public func makeVocabulary(owner: String) -> any VocabularyRegistry {
        controller.makeRegistrar(owner: owner)
    }

    /// Replaces the per-file overrides with `values`, savable properties by name, for the file starting to load: above
    /// settings, and each drops its runtime value (docs/architecture/player-api.md#commands-and-properties). Returns the
    /// names it rejected.
    @discardableResult
    public func replaceFileOverrides(_ values: [String: PropertyValue]) -> [PropertyError] {
        controller.replaceFileOverrides(values)
    }

    // MARK: Modules

    /// Adds a module installed while running; it starts unless `modules.disabled` lists it.
    /// - Throws: `.duplicateModule`, `.reservedID`, or `.unknownModule` for a placement next to a module not added.
    func add(_ module: ExternalModule) throws(ModuleHostError) {
        try host.add(ModuleEntry(module), at: module.placement.position)
        placements[module.id] = module.placement
        moduleStateChanged()
    }

    /// A module uninstalled or upgraded while running: off once no required kind needs it, gone or replaced at the next
    /// launch.
    /// - Throws: `.unknownModule`, `.firstParty`, or `.wouldLeaveMissing` while it is the only provider of a required kind.
    func retire(_ id: String) throws(ModuleHostError) {
        defer { moduleStateChanged() }
        try host.retire(id)
    }

    /// Removes what installs left in `installed`, then makes the installer into it. In `safeMode`, which adds no
    /// external module, a module installed starts at the next launch, and placements are not checked.
    private func makeInstaller(installed: InstalledModules, storage: URL?, safeMode: Bool) -> FlowModuleInstaller {
        installed.removeLeftovers()
        return FlowModuleInstaller(ExternalModuleInstaller(
            installed: installed,
            storage: storage,
            isAdded: { [weak self] id in safeMode || self?.host.modules.contains { $0.id == id } == true },
            didInstall: { [weak self] in if !safeMode { self?.installed($0) } },
            didUninstall: { [weak self] in if !safeMode { self?.uninstalled($0) } }
        ))
    }

    /// Installed while running: added, or, replacing a module added already, retired so the next launch loads it.
    private func installed(_ module: ExternalModule) {
        do {
            if host.modules.contains(where: { $0.id == module.id }) {
                try retire(module.id)
            } else {
                try add(module)
            }
        } catch {
            FlowLog.modules.failure(.error, "installed module \(module.id)", error)
        }
    }

    private func uninstalled(_ id: String) {
        do {
            try retire(id)
        } catch {
            FlowLog.modules.failure(.default, "uninstalled module \(id)", error)
        }
    }

    /// The settings files in `directory`, applied now; settings a release moved are rewritten first.
    private static func startSettings(in directory: URL?, moduleStorage: URL?, sink: PlayerController) -> SettingsFile? {
        guard let directory else { return nil }
        let shaders = moduleStorage?.appending(path: UserShadersModule.id, directoryHint: .isDirectory)
        UserShaderSettingsMigration.migrate(settingsDirectory: directory, shaders: shaders)
        let settings = SettingsFile(directory: directory, sink: sink)
        settings.start()
        return settings
    }

    /// Recovery from a module that crashed Flow while loading (docs/architecture/modules.md#recovery): saved in
    /// `settings.json` so it stays off, or else off for this run.
    private static func disable(_ id: String, settings: SettingsFile?, player: PlayerController) {
        var disabled = player.value(of: .modulesDisabled)
        guard !disabled.contains(id) else { return }
        disabled.append(id)
        FlowLog.modules.publish(.fault, "module \(id) crashed Flow while loading; added to modules.disabled")
        let key = PropertyKey<[String]>.modulesDisabled
        if let settings {
            do {
                try settings.set(setting: key.name, to: disabled.propertyValue)
                return
            } catch {
                FlowLog.modules.failure(.error, "saving modules.disabled", error)
            }
        }
        try? player.set(key, to: disabled)
    }

    /// Undoes a launch that left the `missing` required kinds without a provider; returns the error to throw.
    private static func abandon(missing: [ComponentKind], host: ModuleHost, settings: SettingsFile?, installedDirectory: URL?) -> ModuleHostError {
        let failures = host.modules.compactMap { module in module.failure.map { "\(module.id): \($0)" } }
        settings?.stop()
        host.deactivateAll()
        // Not starting is no crash.
        if let installedDirectory { InstalledModules(directory: installedDirectory).endLaunch() }
        return .missingComponents(missing, failures: failures)
    }

    /// Tells what crashes of the last runs did, then ends this launch's record once `InstalledModules.launchWindow` has
    /// passed. Safe mode helps only against external modules, and not when a module that crashed loading was the cause.
    private func noteLaunch(crashes: Int, interruptedLoad: String?, offersSafeMode: Bool) {
        if let interruptedLoad {
            let name = host.modules.first { $0.id == interruptedLoad }?.name ?? interruptedLoad
            crashNoticeStream.continuation.yield(.moduleDisabled(id: interruptedLoad, name: name))
        } else if crashes >= 2, offersSafeMode {
            crashNoticeStream.continuation.yield(.repeatedLaunchCrashes)
        }
        launchTimer = installedModules.map { installed in
            Task { @concurrent in
                guard await (try? Task.sleep(for: InstalledModules.launchWindow)) != nil else { return }
                installed.endLaunch()
            }
        }
    }

    /// Asks MetricKit for past crashes in an installed module's code (docs/architecture/modules.md#recovery); not without
    /// `Installed Modules/`, as for the launch record.
    private func startCrashReports() {
        guard let installedModules, FileManager.default.fileExists(atPath: installedModules.directory.path(percentEncoded: false)) else { return }
        let reports = CrashReports { [weak self] callStackTrees in
            let crashed = installedModules.crashedModules(callStackTrees)
            Task { @MainActor in self?.modulesCrashed(crashed) }
        }
        reports.start()
        crashReports = reports
    }

    /// Modules a past run crashed in: told unless disabled already, e.g. for crashing while loading.
    func modulesCrashed(_ modules: [(id: String, name: String)]) {
        let disabled = controller.value(of: .modulesDisabled)
        for module in modules where !disabled.contains(module.id) {
            crashNoticeStream.continuation.yield(.moduleCrashed(id: module.id, name: module.name))
        }
    }

    /// At launch, for `activateAll()`: a module its source describes wrongly is left out and logged.
    private static func add(_ module: ExternalModule, to host: ModuleHost) {
        do {
            try host.add(ModuleEntry(module), at: module.placement.position, activate: false)
        } catch {
            FlowLog.modules.failure(.error, "external module \(module.id)", error)
        }
    }

    /// Enables and disables the modules whose entry in `modules.disabled` changed. A module that is the only provider of
    /// a required kind stays active; `modules.list` shows why.
    private func applyDisabled(_ disabled: Set<String>) {
        for error in host.setDisabled(disabled) {
            FlowLog.modules.failure(.default, "modules.disabled", error)
        }
        moduleStateChanged()
    }

    /// After modules start, stop, or fail.
    private func moduleStateChanged() {
        moduleVocabulary.publish(.modulesList, host.modules.map { PlayerModule($0, placement: placements[$0.id]) })
        // A module's settings are known only while it is active.
        settingsFile?.revalidate()
    }

    /// A view that shows video once passed to `attach(_:)`, from the first presenter that offers one; `nil` if none does.
    public func makeVideoView() -> NSView? {
        for factory in store.presenterFactories {
            if let view = factory.makeSurface() as? NSView { return view }
        }
        return nil
    }

    /// Presents video in `view` (from `makeVideoView()`) starting with the next load. A load started while this runs
    /// waits for it; one started before it plays without video. Throws `.displayFailed` if no presenter and display
    /// runtime can show `view`, `.shutDown` after `shutdown()`.
    public func attach(_ view: NSView) async throws(PlayerError) {
        try await session.attach(PresentationSurface(view))
    }

    // MARK: Benchmarks

    // Statistics are read through `api.statistics`, the path frontends use, not here.

    /// Registers `factory` after every module, so module presenters are tried first.
    @_spi(Benchmark) public func register(_ factory: any PresenterFactory) {
        register { registrar throws(RegistrationError) in try registrar.register(factory) }
    }

    /// Registers `node` after every module's, for loads that start afterwards.
    @_spi(Benchmark) public func register(_ node: any RenderNode) {
        register { registrar throws(RegistrationError) in try registrar.register(node) }
    }

    /// Registers a node `type` after every module's, of a runtime a module registered, as a module would.
    @_spi(Benchmark) public func register(_ type: any NodeType) {
        register { registrar throws(RegistrationError) in try registrar.register(type) }
    }

    /// Registers a Frame Graph `runtime` and a node `type` of it after every module's, as a module would.
    @_spi(Benchmark) public func register(_ runtime: any FrameRuntime, type: any NodeType) {
        register { registrar throws(RegistrationError) in
            try registrar.register(runtime)
            try registrar.register(type)
        }
    }

    private func register(_ body: (ComponentRegistrar) throws(RegistrationError) -> Void) {
        let owner = RegistrationOwner(id: "Benchmarks")
        store.add(owner)
        do {
            try body(store.makeRegistrar(owner: owner))
        } catch {
            preconditionFailure("A new registrar is never revoked: \(error)")
        }
    }

    /// Presents video on `surface`, e.g. an offscreen one, starting with the next load.
    @_spi(Benchmark) public func attach(_ surface: PresentationSurface) async throws(PlayerError) {
        try await session.attach(surface)
    }

    /// Stops playback and engine threads, then deactivates modules.
    public func shutdown() async {
        settingsFile?.stop()
        disabledObserver = nil
        launchTimer?.cancel()
        installedModules?.endLaunch()
        crashReports?.stop()
        crashNoticeStream.continuation.finish()
        await session.shutdown()
        host.deactivateAll()
    }
}

extension ModuleEntry {
    init(_ module: ExternalModule) {
        self.init(
            id: module.id,
            name: module.name,
            version: module.version,
            source: module.source,
            isFirstParty: false,
            make: module.make,
            retire: module.retire
        )
    }
}

extension ModulePlacement {
    var position: ComponentStore.Position {
        switch self {
        case .first: .first
        case .last: .last
        case .before(let id): .before(RegistrationOwner(id: id))
        case .after(let id): .after(RegistrationOwner(id: id))
        }
    }
}

extension PlayerModule {
    init(_ status: ModuleHost.Status, placement: ModulePlacement?) {
        self.init(
            id: status.id,
            name: status.name,
            version: status.version,
            source: status.source,
            placement: placement,
            isDisabled: status.isDisabled,
            isActive: status.isActive,
            needsRestart: status.isRetired,
            failure: status.failure,
            onlyProviderOf: status.onlyProviderOf.map(\.rawValue)
        )
    }
}

extension PropertyDescriptor {
    /// `modules.list` and `modules.disabled`: the composition root's, not built in (docs/architecture/modules.md#enabling-and-disabling).
    static let modules: [PropertyDescriptor] = [
        PropertyDescriptor(
            .modulesList,
            default: [],
            readOnly: true,
            summary: "Modules in preference order: id, name, version, source, and placement (third-party ones), isDisabled, "
                + "isActive, needsRestart, failure, and onlyProviderOf (required kinds no other module provides, which keep it active)."
        ),
        PropertyDescriptor(
            .modulesDisabled,
            default: [],
            savable: true,
            summary: "Ids of the modules to turn off, from modules.list; one that is the only provider of a required kind stays active."
        ),
    ]
}
