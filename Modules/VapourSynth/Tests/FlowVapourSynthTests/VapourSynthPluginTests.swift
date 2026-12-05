@testable import FlowVapourSynth
import AppKit
import FlowTestSupport
import Foundation
import SwiftUI
import Synchronization
import Testing

/// The tab's plugin list: VapourSynth's own plugins, listed off the main thread and only when asked.
@MainActor
struct VapourSynthPluginTests {
    nonisolated static let plugin = VapourSynthPlugin(
        identifier: "com.example.flow", namespace: "flow", name: "Flow Test", version: "1.2", path: "/x/plugins/libflow.dylib"
    )

    let calls = PluginListings()

    /// A model whose `listPlugins` records whether it ran on the main thread, then returns `plugin`, or throws while
    /// `calls.fails` is set.
    func makeModel(finds installation: VapourSynthInstallation?) -> VapourSynthModel {
        let calls = calls
        return VapourSynthModel(
            components: RecordingComponentRegistrar(), scripts: VapourSynthScripts(storage: nil),
            locate: { _ throws(VapourSynthUnavailable) in
                guard let installation else { throw VapourSynthModuleTests.missing }
                return installation
            },
            loadedLibrary: { nil },
            listPlugins: { _ in
                calls.onMain.withLock { $0.append(Thread.isMainThread) }
                if calls.fails.load(ordering: .relaxed) { throw VapourSynthError.call("no core") }
                return [Self.plugin]
            }
        )
    }

    @Test func listsOnlyWhenAsked() async throws {
        let model = makeModel(finds: VapourSynthModuleTests.installation)
        model.find("")
        try await until { model.availability != .locating }
        #expect(model.plugins == .notListed)
        #expect(calls.onMain.withLock { $0 }.isEmpty, "Not at activation: listing starts Python")

        model.listInstalledPlugins()
        #expect(model.plugins == .listing)
        try await until { model.plugins != .listing }
        #expect(model.plugins == .listed([Self.plugin]))
        #expect(calls.onMain.withLock { $0 } == [false], "Off the main thread")

        calls.fails.store(true, ordering: .relaxed)
        model.listInstalledPlugins()
        try await until { model.plugins != .listing }
        #expect(model.plugins == .failed("no core"))

        // Another search forgets them: they were the previous install's.
        model.find("/other/libvsscript.dylib")
        #expect(model.plugins == .notListed)
    }

    @Test func listsNothingWithoutVapourSynth() async throws {
        let model = makeModel(finds: nil)
        model.find("")
        try await until { model.availability != .locating }
        model.listInstalledPlugins()
        #expect(model.plugins == .notListed)
        #expect(calls.onMain.withLock { $0 }.isEmpty)
    }

    nonisolated static let builtIn = VapourSynthPlugin(
        identifier: "com.vapoursynth.resize", namespace: "resize", name: "VapourSynth Resize", version: "82.0", path: ""
    )

    @Test(arguments: [VapourSynthPluginList.notListed, .listing, .listed([plugin, builtIn]), .failed("no core")])
    func laysOut(_ plugins: VapourSynthPluginList) {
        let view = Form { VapourSynthPluginsView(plugins: plugins, installation: VapourSynthModuleTests.installation) {} }.formStyle(.grouped)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }

    @Test(.enabled(if: (try? installedVapourSynth.get()) != nil, vapourSynthSkipReason))
    func listsTheInstalledPlugins() throws {
        let installation = try installedVapourSynth.get().installation
        let plugins = try VapourSynthPlugin.list(installation)
        #expect(plugins.map(\.namespace) == plugins.map(\.namespace).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        let std = try #require(plugins.first { $0.identifier == "com.vapoursynth.std" })
        #expect(std.namespace == "std")
        #expect(std.version == installation.release.map { "\($0).0" })
        #expect(std.path.hasPrefix(URL(filePath: installation.library).deletingLastPathComponent().path(percentEncoded: false)))
        #expect(plugins.contains { $0.identifier == "com.vapoursynth.resize" })
        #expect(VapourSynthPlugin.folder(of: installation).hasSuffix("/vapoursynth/plugins"))
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

final class PluginListings: Sendable {
    let onMain = Mutex<[Bool]>([])
    let fails = Atomic(false)
}
