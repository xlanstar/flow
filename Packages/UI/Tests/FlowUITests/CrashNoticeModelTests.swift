@testable import FlowUI
import FlowController
import FlowPlayerAPI
import FlowSettings
import FlowSettingsAPI
import Foundation
import Testing

/// `CrashNoticeModel`: one alert at a time, each notice once; turning off a module writes `modules.disabled`.
@MainActor
final class CrashNoticeModelTests {
    let directory = URL.temporaryDirectory.appending(path: "FlowCrashNoticeModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let controller = PlayerController(vocabulary: .flowUI)
    lazy var settings = SettingsFile(directory: directory, sink: controller)
    var fileURL: URL { directory.appending(path: "settings.json") }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A model that has received `notices`.
    func model(_ notices: [CrashNotice], settings text: String? = nil) async throws -> CrashNoticeModel {
        // The composition root's property, not built in.
        try controller.makeRegistrar(owner: "modules").register(PropertyDescriptor(.modulesDisabled, default: [], savable: true, summary: ""))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let text { try text.write(to: fileURL, atomically: true, encoding: .utf8) }
        settings.start()
        let (stream, sink) = AsyncStream.makeStream(of: CrashNotice.self)
        for notice in notices {
            sink.yield(notice)
        }
        sink.finish()
        let model = CrashNoticeModel(notices: stream, settings: settings, player: controller)
        await model.listening?.value
        return model
    }

    @Test func showsOneNoticeAtATime() async throws {
        let model = try await model([.moduleDisabled(id: "a", name: "A"), .repeatedLaunchCrashes])
        #expect(model.notice == .moduleDisabled(id: "a", name: "A"))
        model.isShowing = false
        #expect(!model.isShowing, "Closes before the next shows")
        await model.showingNext?.value
        #expect(model.notice == .repeatedLaunchCrashes)
        model.isShowing = false
        await model.showingNext?.value
        #expect(model.notice == nil)
    }

    /// MetricKit tells each crash once: the module goes before safe mode, whose restart would lose it.
    @Test func crashedModuleGoesBeforeWaitingSafeMode() async throws {
        let crashed = CrashNotice.moduleCrashed(id: "b", name: "B")
        let model = try await model([.moduleDisabled(id: "a", name: "A"), .repeatedLaunchCrashes, crashed])
        model.isShowing = false
        await model.showingNext?.value
        #expect(model.notice == crashed)
    }

    @Test func crashedModuleReplacesShowingSafeMode() async throws {
        let crashed = CrashNotice.moduleCrashed(id: "b", name: "B")
        let model = try await model([.repeatedLaunchCrashes, crashed])
        await model.showingNext?.value
        #expect(model.notice == crashed, "The safe mode alert closes for it")
        model.isShowing = false
        await model.showingNext?.value
        #expect(model.notice == .repeatedLaunchCrashes)
    }

    @Test func turningOffWritesTheDisabledList() async throws {
        let model = try await model([.moduleCrashed(id: "b", name: "B")], settings: #"{"modules.disabled": ["a"]}"#)
        model.disable("b")
        model.disable("b")
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == #"{"modules.disabled": ["a", "b"]}"#)
        #expect(controller.value(of: .modulesDisabled) == ["a", "b"])
    }

    /// settings.json does not parse: off for this run.
    @Test func turningOffWithoutTheFileLastsThisRun() async throws {
        let model = try await model([.moduleCrashed(id: "b", name: "B")], settings: "{")
        model.disable("b")
        #expect(try String(contentsOf: fileURL, encoding: .utf8) == "{")
        #expect(controller.value(of: .modulesDisabled) == ["b"])
    }

    @Test(arguments: LocalizationTests.languages) func alertsAreTranslated(language: String) {
        let notices: [CrashNotice] = [.moduleDisabled(id: "a", name: "A"), .moduleCrashed(id: "a", name: "A"), .repeatedLaunchCrashes]
        for notice in notices {
            #expect(Localization.resolve(CrashNoticeAlert.title(notice), language) != Localization.resolve(CrashNoticeAlert.title(notice), "en"))
            #expect(Localization.resolve(CrashNoticeAlert.message(notice), language) != Localization.resolve(CrashNoticeAlert.message(notice), "en"))
        }
    }
}
