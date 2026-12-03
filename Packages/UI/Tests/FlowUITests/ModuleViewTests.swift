@testable import FlowUI
import AppKit
import FlowModuleUI
import Observation
import SwiftUI
import Testing

/// Views modules register show where their placement says, made only while shown (docs/architecture/modules.md#module-ui).
@MainActor
struct ModuleViewTests {
    @MainActor
    @Observable
    final class Catalog: ModuleViewCatalog {
        var views: [ModuleView] = []
        var fileImporters: [NodeFileImporter] = []
        var fileLists: [ModuleFileList] = []
        @ObservationIgnored var nodeFilesChanges = 0
        /// Not observed: views append to it while they are made.
        @ObservationIgnored var made: [String] = []

        func nodeFilesChanged() {
            nodeFilesChanges += 1
        }

        func add(_ placement: UIPlacement, _ name: String) {
            views.append(ModuleView(module: "test", name: name, placement: placement, title: name) { [weak self] in
                self?.made.append(name)
                return AnyView(Text(verbatim: name))
            })
        }
    }

    /// Lays `view` out offscreen, as a window would show it.
    func show(_ view: some View) -> NSHostingView<some View> {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Lets SwiftUI apply changes, then lays out again.
    func update(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
    }

    @Test(.timeLimit(.minutes(1)))
    func osdMakesOnlyItsViews() async throws {
        let catalog = Catalog()
        catalog.add(.osd, "a")
        catalog.add(.menu, "menu")
        catalog.add(.osd, "b")
        let host = show(ModuleOSD(catalog: catalog))
        #expect(Set(catalog.made) == ["a", "b"], "Not the menu")
        catalog.views.removeAll { $0.id == "test/a" }
        catalog.add(.osd, "c")
        catalog.made = []
        try await update(host)
        #expect(Set(catalog.made) == ["b", "c"], "Not the revoked one")
    }

    @Test(.timeLimit(.minutes(1)))
    func osdShowsOverTheVideoOnlyWithMedia() async throws {
        let engine = StubEngine()
        let model = PlayerModel(player: engine.player)
        let catalog = Catalog()
        catalog.add(.osd, "osd")
        let host = show(PlayerView(model: model, moduleViews: catalog) { Color.black })
        #expect(catalog.made.isEmpty, "No media")
        await model.open(URL(filePath: "/tmp/clip.mp4"))
        try await update(host)
        #expect(Set(catalog.made) == ["osd"])
    }
}
