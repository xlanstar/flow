@testable import FlowUI
import FlowPlayerAPI
import FlowSettingsAPI
import Foundation
import Testing

/// Records what the Modules page asks of the installer, and each `prepare`'s `progress`; `prepare` waits to be cancelled
/// while `holdsPreparation`, and `checkForUpdates` for `releaseCheck()` while `holdsCheck`.
@MainActor
private final class FakeInstaller: ModuleInstaller {
    var preparations: [URL: Result<PreparedModule, ModuleInstallError>] = [:]
    var holdsPreparation = false
    var holdsCheck = false
    private(set) var heldCheck: CheckedContinuation<Void, Never>?
    var installError: ModuleInstallError?
    var uninstallError: ModuleInstallError?
    var updates: Result<[ModuleUpdate], ModuleInstallError> = .success([])
    var catalogModules: Result<[CatalogModule], ModuleInstallError> = .success([])
    var onCatalogLoad: () -> Void = {}
    /// Each `prepare` of a module of Community Modules, by id.
    var catalogPreparations: [String: Result<PreparedModule, ModuleInstallError>] = [:]
    var folders: [String: URL] = [:]
    private(set) var installed: [PreparedModule] = []
    private(set) var cancelled: [PreparedModule] = []
    private(set) var uninstalled: [String] = []
    private(set) var progress: [@MainActor (ModuleDownloadProgress) -> Void] = []

    func prepare(
        _ url: URL, progress: @escaping @MainActor (ModuleDownloadProgress) -> Void
    ) async throws(ModuleInstallError) -> PreparedModule {
        self.progress.append(progress)
        if holdsPreparation {
            do {
                try await Task.sleep(for: .seconds(3600))
            } catch {
                throw .cancelled
            }
        }
        guard let result = preparations[url] else { throw .unsupportedURL }
        return try result.get()
    }

    func prepare(
        _ module: CatalogModule, progress: @escaping @MainActor (ModuleDownloadProgress) -> Void
    ) async throws(ModuleInstallError) -> PreparedModule {
        self.progress.append(progress)
        guard let result = catalogPreparations[module.id] else { throw .checksumMismatch }
        return try result.get()
    }

    func catalog() async throws(ModuleInstallError) -> [CatalogModule] {
        onCatalogLoad()
        return try catalogModules.get()
    }

    func install(_ module: PreparedModule) throws(ModuleInstallError) {
        if let installError { throw installError }
        installed.append(module)
    }

    func cancel(_ module: PreparedModule) {
        cancelled.append(module)
    }

    func uninstall(_ id: String) throws(ModuleInstallError) {
        if let uninstallError { throw uninstallError }
        uninstalled.append(id)
    }

    func checkForUpdates() async throws(ModuleInstallError) -> [ModuleUpdate] {
        if holdsCheck { await withCheckedContinuation { heldCheck = $0 } }
        return try updates.get()
    }

    func releaseCheck() {
        heldCheck?.resume()
        heldCheck = nil
    }

    func dataFolder(of id: String) -> URL? {
        folders[id]
    }
}

/// `ModuleInstallModel`: prepare, then install once confirmed; cancel, uninstall, and check for updates.
@MainActor
struct ModuleInstallModelTests {
    private let installer = FakeInstaller()
    private let model: ModuleInstallModel
    private let file = URL(filePath: "/tmp/AV1.flowmodule")
    private let module = PreparedModule(preparation: UUID(), id: "com.example.av1", name: "AV1", version: "1.0.0", source: "file")
    /// `module`, in a newer version.
    private let listed = listing(id: "com.example.av1", name: "AV1")

    private static func listing(id: String, name: String) -> CatalogModule {
        CatalogModule(
            id: id,
            name: name,
            summary: "Decodes AV1.",
            version: "1.1.0",
            license: "MIT",
            repository: URL(filePath: "/repository"),
            url: URL(filePath: "/download"),
            sha256: ""
        )
    }

    init() {
        model = ModuleInstallModel(installer: installer)
        installer.preparations[file] = .success(module)
    }

    private func prepare(_ url: URL) async {
        model.prepare(url)
        await model.preparation?.value
    }

    @Test func installsOnceConfirmed() async {
        model.prepare(file)
        #expect(model.phase == .preparing(nil))
        #expect(model.isShowingConfirmation)
        await model.preparation?.value
        #expect(model.phase == .confirming(module))
        model.install()
        #expect(installer.installed == [module])
        #expect(model.phase == .idle)
        #expect(!model.isShowingConfirmation)
        #expect(model.failure == nil)
    }

    /// Cancel and Escape, which dismisses the sheet, discard the module.
    @Test func dismissingDiscardsTheModule() async {
        await prepare(file)
        model.isShowingConfirmation = false
        #expect(installer.cancelled == [module])
        #expect(model.phase == .idle)
        model.install()
        #expect(installer.installed.isEmpty)
    }

    @Test func cancelStopsThePreparation() async {
        installer.holdsPreparation = true
        model.prepare(file)
        let preparation = model.preparation
        model.cancel()
        await preparation?.value
        #expect(model.phase == .idle)
        #expect(model.failure == nil, "Cancelled by the user: nothing to report")
        #expect(installer.cancelled.isEmpty)
    }

    /// A module ready after its preparation was cancelled is discarded, not shown.
    @Test func moduleReadyAfterCancelIsDiscarded() async {
        model.prepare(file)
        let preparation = model.preparation
        model.cancel()
        await preparation?.value
        #expect(installer.cancelled == [module])
        #expect(model.phase == .idle)
    }

    /// Opening another module replaces the one waiting.
    @Test func anotherModuleReplacesTheOneWaiting() async {
        let other = URL(filePath: "/tmp/HLS.flowmodule")
        let hls = PreparedModule(preparation: UUID(), id: "com.example.hls", name: "HLS", version: "2.0.0", source: "file")
        installer.preparations[other] = .success(hls)
        await prepare(file)
        await prepare(other)
        #expect(installer.cancelled == [module])
        #expect(model.phase == .confirming(hls))
    }

    /// The download's progress shows while preparing; that of a replaced preparation, or of one whose module is ready,
    /// does not.
    @Test func showsTheDownloadProgress() async throws {
        let half = ModuleDownloadProgress(received: 2000, total: 4000)
        installer.holdsPreparation = true
        model.prepare(file)
        let replaced = try await progress(ofPreparation: 0)
        replaced(half)
        #expect(model.phase == .preparing(half))

        model.prepare(file)
        let current = try await progress(ofPreparation: 1)
        replaced(ModuleDownloadProgress(received: 3000, total: 4000))
        #expect(model.phase == .preparing(nil))
        let unknownTotal = ModuleDownloadProgress(received: 1000, total: nil)
        current(unknownTotal)
        #expect(model.phase == .preparing(unknownTotal))

        installer.holdsPreparation = false
        await prepare(file)
        try await progress(ofPreparation: 2)(half)
        #expect(model.phase == .confirming(module))
    }

    /// The `progress` the model gave the installer's `prepare` call `index`, once the preparation's task made it.
    private func progress(ofPreparation index: Int) async throws -> @MainActor (ModuleDownloadProgress) -> Void {
        for _ in 0..<1000 where installer.progress.count <= index {
            await Task.yield()
        }
        return try #require(installer.progress.dropFirst(index).first)
    }

    @Test func failuresAreReported() async {
        installer.preparations[file] = .failure(.invalidModule("built for ABI 9"))
        await prepare(file)
        #expect(model.phase == .idle)
        #expect(model.failure == ModuleInstallModel.Failure.install(.invalidModule("built for ABI 9")))
        model.isShowingFailure = false
        #expect(model.failure == nil)

        installer.preparations[file] = .success(module)
        installer.installError = .failed("disk full")
        await prepare(file)
        model.install()
        #expect(model.failure == ModuleInstallModel.Failure.install(.failed("disk full")))
    }

    @Test func uninstallsInstalledModulesOnce() {
        let installed = PlayerModule(id: "com.example.av1", name: "AV1", version: "1.0.0", source: "file", isDisabled: false, isActive: true)
        #expect(model.canUninstall(installed))
        #expect(!model.canUninstall(PlayerModule(id: "dev.lanstar.flow.file", name: "File", isDisabled: false, isActive: true)))
        #expect(!model.canUninstall(PlayerModule(
            id: "com.example.dev",
            name: "Dev",
            version: "0.1.0",
            source: "development",
            isDisabled: false,
            isActive: true
        )))
        model.uninstall(installed.id)
        #expect(installer.uninstalled == [installed.id])
        #expect(!model.canUninstall(installed), "Listed until a restart")

        installer.uninstallError = .notInstalled("com.example.hls")
        model.uninstall("com.example.hls")
        #expect(model.failure == ModuleInstallModel.Failure.uninstall(.notInstalled("com.example.hls")))
    }

    /// An update installs like any module: prepared, then confirmed; it then leaves the list.
    @Test func updatesInstallOnceConfirmed() async throws {
        let url = try #require(URL(string: "https://github.com/example/av1/releases/download/v1.1.0/AV1.flowmodule"))
        let update = ModuleUpdate(id: module.id, version: "1.0.0", newVersion: "1.1.0", source: .url(url))
        let newer = PreparedModule(
            preparation: UUID(),
            id: module.id,
            name: "AV1",
            version: "1.1.0",
            source: "github:example/av1",
            change: .upgrade(from: "1.0.0")
        )
        installer.updates = .success([update])
        installer.preparations[url] = .success(newer)
        #expect(model.updates == nil)
        model.checkForUpdates()
        #expect(model.isCheckingForUpdates)
        await model.updateCheck?.value
        #expect(!model.isCheckingForUpdates)
        #expect(model.update(for: module.id) == update)

        model.prepare(update.source)
        await model.preparation?.value
        #expect(model.phase == .confirming(newer))
        model.install()
        #expect(installer.installed == [newer])
        #expect(model.updates == [])
    }

    /// A module uninstalled while the check runs gets no update from its answer, which would reinstall it.
    @Test func uninstallDuringTheCheckDropsItsUpdate() async throws {
        let url = try #require(URL(string: "https://github.com/example/av1/releases/download/v1.1.0/AV1.flowmodule"))
        installer.updates = .success([ModuleUpdate(id: module.id, version: "1.0.0", newVersion: "1.1.0", source: .url(url))])
        installer.holdsCheck = true
        model.checkForUpdates()
        while installer.heldCheck == nil {
            await Task.yield()
        }
        model.uninstall(module.id)
        installer.releaseCheck()
        await model.updateCheck?.value
        #expect(model.updates == [])
        #expect(model.update(for: module.id) == nil)
    }

    /// Community Modules shows by name, and stays while and if it does not load again.
    @Test func reloadsCommunityModules() async {
        installer.catalogModules = .failure(.network("offline"))
        #expect(model.catalog == nil)
        await model.loadCatalog()
        #expect(model.catalog == .failure(.network("offline")))

        let hls = Self.listing(id: "com.example.hls", name: "HLS")
        installer.catalogModules = .success([hls, listed])
        installer.onCatalogLoad = { [model] in #expect(model.catalog == nil, "Loading, not failed, while it tries again") }
        await model.loadCatalog()
        #expect(model.catalog == .success([listed, hls]))

        installer.catalogModules = .failure(.network("offline"))
        installer.onCatalogLoad = { [model, listed] in #expect(model.catalog == .success([listed, hls])) }
        await model.loadCatalog()
        #expect(model.catalog == .success([listed, hls]))

        installer.catalogModules = .success([hls])
        await model.loadCatalog()
        #expect(model.catalog == .success([hls]))
    }

    /// The page went away while the list loaded.
    @Test func cancelledCatalogLoadIsNotAFailure() async {
        installer.catalogModules = .failure(.cancelled)
        let load = Task { await model.loadCatalog() }
        load.cancel()
        await load.value
        #expect(model.catalog == nil)
    }

    /// A module Community Modules lists installs like any other, also as an update.
    @Test func installsFromCommunityModules() async {
        let prepared = PreparedModule(preparation: UUID(), id: module.id, name: "AV1", version: "1.1.0", source: "catalog")
        installer.catalogPreparations[module.id] = .success(prepared)
        model.prepare(.catalog(listed))
        await model.preparation?.value
        #expect(model.phase == .confirming(prepared))
        model.install()
        #expect(installer.installed == [prepared])

        installer.catalogPreparations[module.id] = nil
        model.prepare(.catalog(listed))
        await model.preparation?.value
        #expect(model.failure == .install(.checksumMismatch))
    }

    /// A `flow://install` link names a module of Community Modules, and leaves an install in progress alone.
    @Test func installsTheModuleOfALink() async {
        let prepared = PreparedModule(preparation: UUID(), id: module.id, name: "AV1", version: "1.1.0", source: "catalog")
        installer.catalogModules = .success([listed])
        installer.catalogPreparations[module.id] = .success(prepared)
        model.prepareListed(module.id)
        #expect(model.isShowingConfirmation)
        await model.preparation?.value
        #expect(model.phase == .confirming(prepared))
        #expect(installer.installed.isEmpty, "Only once confirmed")

        model.prepareListed("com.example.hls")
        await model.preparation?.value
        #expect(model.phase == .confirming(prepared))
        #expect(installer.cancelled.isEmpty)

        model.cancel()
        model.prepareListed("com.example.hls")
        await model.preparation?.value
        #expect(model.phase == .idle)
        #expect(model.failure == .install(.notListed("com.example.hls")))
    }

    @Test func failedUpdateCheckIsReported() async {
        installer.updates = .failure(.httpStatus(403))
        model.checkForUpdates()
        await model.updateCheck?.value
        #expect(model.failure == ModuleInstallModel.Failure.checkForUpdates(.httpStatus(403)))
        #expect(model.updates == nil)
        #expect(!model.isCheckingForUpdates)
    }

    @Test func dataFolderComesFromTheInstaller() {
        installer.folders[module.id] = URL(filePath: "/tmp/Modules/com.example.av1/")
        #expect(model.dataFolder(of: module.id) == URL(filePath: "/tmp/Modules/com.example.av1/"))
        #expect(model.dataFolder(of: "com.example.none") == nil)
    }

    /// A crash alert's “Show Modules”: the settings window shows the page and clears the request.
    @Test func modulesPageIsRequested() {
        #expect(!model.isModulesPageRequested)
        model.showModulesPage()
        #expect(model.isModulesPageRequested)
    }

    @Test(arguments: [
        ("/tmp/AV1.flowmodule", true), ("/tmp/AV1.FlowModule", true), ("/tmp/movie.mp4", false),
        ("https://example.com/AV1.flowmodule", false),
    ])
    func takesFlowModuleFiles(path: String, isModule: Bool) throws {
        let url = try #require(path.hasPrefix("/") ? URL(filePath: path) : URL(string: path))
        #expect(ModuleInstallModel.isModuleFile(url) == isModule)
    }

    @Test func describesModules() throws {
        #expect(ModuleDescription.source("github:example/av1") == "github.com/example/av1")
        #expect(ModuleDescription.source("catalog") == String(localized: .flowUI("Community Modules")))
        #expect(ModuleDescription.source("other") == "other")
        #expect(try ModuleDescription.repository(#require(URL(string: "https://github.com/example/av1/"))) == "example/av1")
        #expect(try ModuleDescription.repository(#require(URL(string: "https://example.com:8443/av1"))) == "example.com:8443/av1")
        #expect(ModuleDescription.gitHubRepository("github:example/av1") == URL(string: "https://github.com/example/av1"))
        #expect(ModuleDescription.gitHubRepository("file") == nil)
        #expect(Localization.resolve(ModuleDescription.permissions, "de").hasPrefix("Module sind nicht signiert"), "Its key matches the catalog")
        #expect(ModuleDescription.placement(.last) { $0 } == nil)
        let before = ModuleDescription.placement(.before("dev.lanstar.flow.ffmpeg")) { _ in "FFmpeg" }
        #expect(before.map { Localization.resolve($0, "en") } == "Tried before FFmpeg.")
        #expect(Localization.resolve(ModuleDescription.title(module), "en") == "Install “AV1”?")
        let newer = PreparedModule(preparation: UUID(), id: module.id, name: "AV1", version: "1.1.0", source: "file", change: .upgrade(from: "1.0.0"))
        #expect(ModuleDescription.version(newer) == "1.0.0 → 1.1.0")
        #expect(Localization.resolve(ModuleDescription.action(newer.change), "en") == "Update")
        let english = Locale(identifier: "en")
        #expect(ModuleDescription.downloaded(ModuleDownloadProgress(received: 12_300_000, total: 456_000_000), locale: english) == "12.3 MB of 456 MB")
        #expect(ModuleDescription.downloaded(ModuleDownloadProgress(received: 12_300_000, total: nil), locale: english) == "12.3 MB")
    }
}
