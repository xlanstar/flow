@testable import FlowUI
import FlowController
import FlowModuleUI
import FlowPlayerAPI
import FlowSettings
import FlowSettingsAPI
import Foundation
import SwiftUI
import Testing

/// The settings window edits `settings.json` through `UserSettings` and keeps no values of its own.
@MainActor
final class SettingsModelTests {
    let directory = URL.temporaryDirectory.appending(path: "FlowSettingsModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }

    // `SettingsFile` stops watching when released.
    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func start(_ text: String?) throws -> SettingsModel {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let text { try text.write(to: fileURL, atomically: true, encoding: .utf8) }
        settings.start()
        return SettingsModel(settings: settings, player: controller)
    }

    @Test func showsTheFileElseDefaults() throws {
        let model = try start(#"{"playback.rate": 3, "mcp.enabled": true}"#)
        #expect(model.rate == 3)
        #expect(model.rates == [0.5, 0.75, 1, 1.25, 1.5, 2, 3])
        #expect(model.isMCPEnabled)
        #expect(model.volume == 100)
        #expect(model.mcpPort == 17_996)
        #expect(model.showsThumbnails)
        #expect(!model.normalizesLoudness)
        #expect(model.canEdit)
    }

    @Test func editsWriteTheFileAndApply() throws {
        let model = try start("{\n    // mine\n}\n")
        model.isMuted = true
        model.mcpPort = 18_000
        model.showsThumbnails = false
        model.normalizesLoudness = true
        #expect(try String(contentsOf: fileURL, encoding: .utf8)
            == "{\n    // mine\n    \"audio.mute\": true,\n    \"mcp.port\": 18000,\n    \"window.thumbnails\": false,\n"
            + "    \"audio.normalize\": true\n}\n")
        #expect(controller.value(of: .audioMute))
        #expect(controller.value(of: .audioNormalize))
        #expect(!controller.value(of: .windowThumbnails))
        #expect(model.isMuted)
    }

    @Test func sliderWritesOnceItSettles() async throws {
        let model = try start(nil)
        model.volume = 40.4
        model.volume = 55.2
        // Whole percents, shown at once.
        #expect(model.volume == 55)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        try await #require(model.sliderWrite).value
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{\n    \"audio.volume\": 55\n}\n")
        #expect(controller.value(of: .audioVolume) == 55)
    }

    @Test func adjustmentSlidersWriteWholeStepsAndReset() async throws {
        let model = try start(#"{"video.gamma": -30}"#)
        #expect(model.gamma == -30)
        #expect(model.isAdjusted("video.gamma"))
        #expect(!model.isAdjusted("video.brightness"))
        model.brightness = 12.4
        // Another slider writes the pending one at once.
        model.contrast = -7.6
        #expect(model.brightness == 12)
        #expect(controller.value(of: .videoBrightness) == 12)
        try await #require(model.sliderWrite).value
        #expect(controller.value(of: .videoContrast) == -8)
        model.saturation = 40
        #expect(model.isAdjusted("video.saturation"))
        for key in [PropertyKey<Int>.videoGamma, .videoBrightness, .videoSaturation] {
            model.resetSlider(key.name)
            #expect(!model.isAdjusted(key.name))
        }
        try await #require(model.sliderWrite).value
        for name in ["video.gamma", "video.brightness"] {
            #expect(settings.value(ofSetting: name) == .int(0), "\(name)")
        }
        #expect(settings.value(ofSetting: "video.contrast") == .int(-8), "Only the reset ones change")
        #expect(settings.value(ofSetting: "video.saturation") == nil, "The pending value is dropped")
    }

    /// Double-clicking a slider writes its default; a default already shown writes nothing.
    @Test func sliderResetWritesTheDefault() throws {
        let model = try start(#"{"audio.volume": 40}"#)
        model.resetSlider(PropertyKey<Double>.audioVolume.name)
        #expect(model.volume == 100)
        #expect(settings.value(ofSetting: "audio.volume") == .double(100))
        model.resetSlider(PropertyKey<Int>.renderSharpen.name)
        #expect(settings.value(ofSetting: "render.sharpen") == nil)
    }

    /// The Audio, Video, and Subtitles pages' settings beyond the player controls'.
    @Test func passthroughRotationAndSubtitles() async throws {
        let model = try start(#"{"video.rotate": 450, "audio.volume": 100, "sub.pos": 80}"#)
        #expect(model.rotation == 90, "One of the choices")
        #expect(!model.isAdjusted("audio.volume"), "An integer in the file equals the Double default")
        #expect(model.isAdjusted("sub.pos"))
        model.passesThrough = true
        model.rotation = 90
        #expect(controller.value(of: .audioPassthrough))
        #expect(controller.value(of: .videoRotate) == 90)
        model.subtitleScale = 1.2649
        #expect(model.subtitleScale == 1.25, "Steps of 5%")
        #expect(model.isAdjusted("sub.scale"), "Counts the value still waiting")
        try await #require(model.sliderWrite).value
        #expect(controller.value(of: .subScale) == 1.25)
        model.resetSlider("sub.pos")
        #expect(model.subtitlePosition == 100)
        #expect(controller.value(of: .subPos) == 100)
    }

    @Test func rejectedEditsExplainWhy() throws {
        let model = try start(nil)
        model.mcpPort = 0
        #expect(model.errorMessage == String(localized: SettingsError.invalidValue("mcp.port").message))
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func moduleSwitchesWriteTheDisabledList() throws {
        // The composition root's property, not built in.
        try controller.makeRegistrar(owner: "modules").register(PropertyDescriptor(.modulesDisabled, default: [], savable: true, summary: ""))
        let model = try start(#"{"modules.disabled": ["a"]}"#)
        #expect(!model[isModuleEnabled: "a"])
        model[isModuleEnabled: "b"] = false
        model[isModuleEnabled: "a"] = true
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == #"{"modules.disabled": ["b"]}"#)
        #expect(controller.value(of: .modulesDisabled) == ["b"])

        let only = PlayerModule(id: "b", name: "B", isDisabled: true, isActive: true, onlyProviderOf: ["presenter"])
        #expect(model.canToggle(only), "Turned off but kept on: can be turned on")
        model[isModuleEnabled: "b"] = true
        #expect(!model.canToggle(only), "Its only provider: can't be turned off")
        #expect(!model.canToggle(PlayerModule(id: "c", name: "C", isDisabled: false, isActive: true, needsRestart: true)))
        #expect(model.canToggle(PlayerModule(id: "c", name: "C", isDisabled: false, isActive: true)))
    }

    @Test func aRetiredModuleAsksForARestart() throws {
        try controller.makeRegistrar(owner: "modules").register(PropertyDescriptor(.modulesList, default: [], readOnly: true, summary: ""))
        let model = try start(nil)
        controller.publish(.modulesList, [PlayerModule(id: "a", name: "A", isDisabled: false, isActive: true)])
        #expect(!model.needsRestart)
        controller.publish(.modulesList, [
            PlayerModule(id: "a", name: "A", isDisabled: false, isActive: true),
            PlayerModule(id: "b", name: "B", isDisabled: false, isActive: false, needsRestart: true),
        ])
        #expect(model.needsRestart)
    }

    @Test func renderChoicesComeFromThePlayer() async throws {
        controller.publish(.renderScalers, ["lanczos", "mitchell"])
        controller.publish(.renderToneMappers, ["hable"])
        let model = try start(#"{"render.scale": "gone", "render.dither": "no"}"#)
        #expect(model.scalerChoices == ["auto", "bilinear", "lanczos", "mitchell", "gone"], "The file's value stays offered")
        #expect(model.toneMapperChoices == ["auto", "system", "bt2390", "hable"])
        #expect(model.dithererChoices == ["auto", "no", "ordered"])
        #expect(model.ditherer == "no")
        #expect(!model.offersSharpening)
        model.scaler = "mitchell"
        model.scaleLight = .linear
        model.toneMapper = "hable"
        #expect(controller.value(of: .renderScale) == "mitchell")
        #expect(controller.value(of: .renderScaleLight) == .linear)
        #expect(controller.value(of: .renderToneMap) == "hable")
        #expect(model.scalerChoices == ["auto", "bilinear", "lanczos", "mitchell"])
        #expect(model.videoSync == .displayResample)
        model.videoSync = .audio
        #expect(controller.value(of: .videoSync) == .audio)
        #expect(try String(contentsOf: fileURL, encoding: .utf8).contains(#""video.sync": "audio""#))

        try controller.makeRegistrar(owner: "effects").register(PropertyDescriptor(.renderSharpen, default: 0, savable: true, summary: ""))
        #expect(model.offersSharpening)
        model.sharpening = 40.4
        #expect(model.sharpening == 40)
        try await #require(model.sliderWrite).value
        #expect(controller.value(of: .renderSharpen) == 40)
    }

    @Test func moduleViewsSaveSettingsLikeThePages() throws {
        let model = try start("{}\n")
        let path = PropertyKey<String>("module.path")
        try controller.makeRegistrar(owner: "module").register(PropertyDescriptor(path, default: "", savable: true, summary: ""))
        model.saveSetting(path, to: "/x")
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{\n    \"module.path\": \"/x\"\n}\n")
        #expect(controller.value(of: path) == "/x")

        model.saveSetting(PropertyKey<Bool>.playbackPaused, to: true)
        #expect(model.errorMessage == String(localized: SettingsError.notSavable("playback.paused").message))
    }

    @Test func moduleViewsReportNodeFileChanges() throws {
        let model = try start("{}\n")
        let catalog = ModuleViewTests.Catalog()
        catalog.views = [
            ModuleView(module: "test", name: "tab", placement: .tab, title: "Tab") { AnyView(NodeFilesChangedProbe()) },
        ]
        let host = NSHostingView(rootView: SettingsPaneView(model: model, pane: .module("test/tab"), catalog: catalog, restart: nil))
        host.layoutSubtreeIfNeeded()
        #expect(catalog.nodeFilesChanges == 1)
    }

    @Test func searchFindsPagesBySettingTitleOrKey() throws {
        let model = try start(nil)
        let panes = SettingsPane.groups.flatMap(\.self)
        let search = SettingsSearch(model: model, catalog: nil, locale: Locale(identifier: "zh-Hant"))
        #expect(search.results(for: " ", in: panes) == nil)
        let brightness = SettingsSearch.Result(pane: .video, matches: ["亮度"])
        #expect(search.results(for: "亮度", in: panes)?.first == brightness)
        #expect(search.results(for: "BRIGHT", in: panes)?.first == brightness, "English titles match too")
        #expect(search.results(for: "video.brightness", in: panes) == [brightness])
        #expect(search.results(for: "video.sync", in: panes) == [SettingsSearch.Result(pane: .video, matches: ["影像同步"])])
        #expect(search.results(for: "interface", in: panes) == [SettingsSearch.Result(pane: .interface, matches: [])], "By the page's title")
        #expect(search.results(for: "zzz", in: panes) == [])
    }

    @Test func searchFindsShortcutsByTitleOrWholeKey() throws {
        let model = try start(nil)
        let panes = SettingsPane.groups.flatMap(\.self)
        let search = SettingsSearch(model: model, catalog: nil, locale: Locale(identifier: "en"))
        let mute = try #require(search.results(for: "mute", in: panes))
        #expect(mute.map(\.pane) == [.audio, .shortcuts])
        #expect(mute.last?.matches == ["Mute"])
        #expect(search.results(for: "space", in: panes)?.map(\.pane) == [.shortcuts])
    }

    @Test func syntaxErrorsStopEditing() throws {
        let model = try start(#"{"audio.volume" 1}"#)
        #expect(!model.canEdit)
    }
}

/// Reports a change of node files once shown, as a module's tab does after an import.
private struct NodeFilesChangedProbe: View {
    @Environment(\.nodeFilesChanged) private var nodeFilesChanged

    var body: some View {
        Color.clear.onAppear { nodeFilesChanged?() }
    }
}
