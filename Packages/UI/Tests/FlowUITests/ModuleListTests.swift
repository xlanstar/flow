@testable import FlowUI
import AppKit
import FlowPlayerAPI
import Foundation
import Testing

/// The Modules page's list: installed modules and Community Modules as one, searched and filtered.
struct ModuleListTests {
    private let builtIn = PlayerModule(id: "dev.lanstar.flow.ffmpeg", name: "FFmpeg", isDisabled: false, isActive: true)
    private let repository = URL(filePath: "/listed")

    private func installed(_ id: String, _ name: String, version: String = "1.0.0", source: String = "catalog") -> PlayerModule {
        PlayerModule(id: id, name: name, version: version, source: source, isDisabled: false, isActive: true)
    }

    private func listed(_ id: String, _ name: String, version: String = "1.0.0") -> CatalogModule {
        CatalogModule(
            id: id, name: name, summary: "Upscales anime.", version: version, license: "MIT", repository: repository, url: repository, sha256: ""
        )
    }

    private func entry(_ module: PlayerModule?, _ listed: CatalogModule?, uninstalled: Set<String> = []) throws -> ModuleListEntry {
        let entries = ModuleListEntry.entries(modules: module.map { [$0] } ?? [], listed: listed.map { [$0] } ?? [], uninstalled: uninstalled)
        #expect(entries.count == 1)
        return try #require(entries.first)
    }

    @Test func mergesByIDAndSortsByName() {
        let entries = ModuleListEntry.entries(
            modules: [builtIn, installed("b", "beta")],
            listed: [listed("b", "Beta"), listed("a", "Alpha")],
            uninstalled: []
        )
        #expect(entries.map(\.id) == ["a", "b", builtIn.id])
        #expect(entries.map(\.isInstalled) == [false, true, true])
        #expect(entries.map(\.isBuiltIn) == [false, false, true])
        #expect(entries[1].module != nil && entries[1].listed != nil)
    }

    /// The listed version installs unless it is there already; one uninstalled can be installed again before a restart.
    @Test func offersTheListedVersion() throws {
        let release = listed("a", "A", version: "1.1.0")
        #expect(try entry(nil, release).installable == release)
        #expect(try entry(installed("a", "A"), release).installable == release)
        #expect(try entry(installed("a", "A", version: "1.1.0"), release).installable == nil)
        #expect(try entry(installed("a", "A", version: "1.1.0"), release, uninstalled: ["a"]).installable == release)
        #expect(try entry(installed("a", "A"), nil).installable == nil)
    }

    @Test func linksWhereTheModuleCameFrom() throws {
        let release = listed("a", "A")
        #expect(try entry(nil, release).repository == repository)
        #expect(try entry(installed("a", "A"), release).repository == repository)
        #expect(try entry(installed("a", "A", source: "github:fork/a"), release).repository == URL(string: "https://github.com/fork/a"))
        #expect(try entry(installed("a", "A", source: "file"), release).repository == nil)
        #expect(try entry(installed("a", "A"), nil).repository == nil, "Not listed, or the list did not load")
    }

    @Test func filters() {
        let entries = ModuleListEntry.entries(modules: [builtIn, installed("b", "Beta")], listed: [listed("a", "Alpha")], uninstalled: [])
        func shown(_ filter: ModuleFilter) -> [String] { entries.filter(filter.includes).map(\.name) }

        var filter = ModuleFilter()
        #expect(shown(filter) == ["Alpha", "Beta"], "Hides the modules built in by default")
        filter[isShowingOnly: .installed] = true
        #expect(shown(filter) == ["Beta"])
        filter.hidesBuiltIn = false
        #expect(shown(filter) == ["Beta", "FFmpeg"])
        filter[isShowingOnly: .notInstalled] = true
        #expect(!filter[isShowingOnly: .installed])
        #expect(shown(filter) == ["Alpha"])
        filter[isShowingOnly: .notInstalled] = false
        #expect(filter.installation == nil)
        #expect(shown(filter) == ["Alpha", "Beta", "FFmpeg"])
        filter.query = " ffm "
        #expect(shown(filter) == ["FFmpeg"])
        filter.query = "anime"
        #expect(shown(filter) == ["Alpha"], "Its summary")
    }

    @MainActor
    @Test func gitHubMarkLoads() {
        #expect(RepositoryLink.gitHubMark.size == CGSize(width: 24, height: 24))
    }
}
