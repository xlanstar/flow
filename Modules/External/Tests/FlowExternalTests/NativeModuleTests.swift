@testable import FlowExternal
import FlowModuleABI
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Testing

@MainActor
struct NativeModuleTests {
    /// `flow-module verify` checks modules against `HostSupport.flow` without loading Flow.
    @Test func hostSupportMatchesTheLoader() {
        #expect(HostSupport.flow.capabilities == NativeHost.capabilities)
        #expect(Array(HostSupport.flow.abiMajors.reversed()) == LoadedImage.abiMajors)
    }

    @Test func loadsNothingUntilActivate() async throws {
        let fixture = try await TestModule()
        let module = NativeModule(bundle: fixture.bundle)
        #expect(!fixture.isLoaded)
        try module.activate(RecordingComponentRegistrar().context)
        #expect(fixture.isLoaded)
    }

    /// The binary also exports flow_module_v1, which aborts: Flow calls only v0, the newest it supports.
    @Test func registersEveryComponentThroughTheNewestSupportedEntry() async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)

        #expect(registrar.mediaSources.map(\.id) == ["com.example.synthetic.source"])
        #expect(registrar.mediaSources.first?.schemes == ["test", "test2"])
        #expect(registrar.demuxers.map(\.id) == ["com.example.synthetic.demuxer"])
        #expect(registrar.videoDecoders.map(\.id) == ["com.example.synthetic.video"])
        #expect(registrar.audioDecoders.map(\.id) == ["com.example.synthetic.audio"])
        #expect(registrar.subtitleDecoders.map(\.id) == ["com.example.synthetic.subtitle"])
        #expect(registrar.vocabulary.properties.map(\.name) == ["com.example.synthetic.strength"])
        for kind in ["source", "demuxer", "video", "audio", "subtitle", "strength"] {
            #expect(fixture.counter("register_\(kind)") == Int64(FLOW_OK), "\(kind)")
        }
        #expect(fixture.counter("host_capabilities") == Int64(NativeHost.capabilities.count))
    }

    /// Ids must start with the manifest's id and a dot: `com.example.synth` is a prefix of the module's ids without one.
    @Test(arguments: ["com.example.other", "com.example.synth"])
    func refusesIDsOutsideTheModulesID(_ id: String) async throws {
        let fixture = try await TestModule(defines: ["TEST_NODE"], manifest: TestModule.manifest.merging(["id": id]) { $1 })
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        #expect(fixture.text("module_id") == id)
        for kind in ["source", "demuxer", "video", "audio", "subtitle", "strength", "invert", "probe", "broken"] {
            #expect(fixture.counter("register_\(kind)") == Int64(FLOW_ERROR_FAILED), "\(kind)")
        }
        #expect(fixture.text("register_failure") == #"component id "com.example.synthetic.broken" must start with "\#(id)." (the manifest's id and a dot)"#)
        #expect(registrar.mediaSources.isEmpty && registrar.subtitleDecoders.isEmpty && registrar.renderNodes.isEmpty)
    }

    @Test func entryRunsOncePerProcess() async throws {
        let fixture = try await TestModule()
        for _ in 0..<2 {
            let module = NativeModule(bundle: fixture.bundle)
            try module.activate(RecordingComponentRegistrar().context)
            module.deactivate()
        }
        #expect(fixture.counter("entry") == 1)
        #expect(fixture.counter("activate") == 2)
        #expect(fixture.counter("deactivate") == 2)
    }

    @Test func registryIsRevokedAfterDeactivate() async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        let module = NativeModule(bundle: fixture.bundle)
        try module.activate(registrar.context)
        #expect(fixture.registerAgain() == FLOW_OK)
        #expect(registrar.demuxers.map(\.id) == ["com.example.synthetic.demuxer", "com.example.synthetic.late"])
        module.deactivate()
        #expect(fixture.registerAgain() == FLOW_ERROR_REVOKED)
        #expect(registrar.demuxers.count == 2)
        // The vocabulary goes with the activation too.
        let registry = try #require(LoadedImage.loaded(fixture.bundle)?.registry.vtable.pointee)
        let property = #"{"name": "com.example.synthetic.late", "type": "bool", "default": false, "summary": "Late."}"#
        let late = withModuleError { error in withFlowStr(property) { registry.register_property(registry.ctx, $0, error) } }
        #expect(late.code == FLOW_ERROR_REVOKED)
        #expect(registrar.vocabulary.properties.count == 1)
    }

    @Test func registersOnlyCapabilitiesFlowHas() async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        let capabilities = NativeHost.capabilities.subtracting([FLOW_CAP_AUDIO_DECODER])
        try NativeModule(bundle: fixture.bundle, capabilities: capabilities).activate(registrar.context)
        #expect(fixture.counter("host_capabilities") == Int64(capabilities.count))
        #expect(fixture.counter("register_audio") == Int64(FLOW_ERROR_INCOMPATIBLE))
        #expect(fixture.text("register_failure") == "Flow lacks audio.decoder")
        #expect(registrar.audioDecoders.isEmpty)
        #expect(registrar.videoDecoders.count == 1)
    }

    @Test func registersOnlyCapabilitiesTheModuleUses() async throws {
        let fixture = try await TestModule(defines: ["TEST_NO_SUBTITLE_USE"])
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        #expect(fixture.counter("register_subtitle") == Int64(FLOW_ERROR_INCOMPATIBLE))
        #expect(fixture.text("register_failure")
            == "subtitle.decoder is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)")
        #expect(registrar.subtitleDecoders.isEmpty)
        #expect(registrar.audioDecoders.count == 1)
    }

    @Test func refusesRequiredCapabilitiesBeforeLoading() async throws {
        var manifest = TestModule.manifest
        manifest["requires"] = [FLOW_CAP_VIDEO_DECODER, "x-missing"]
        let fixture = try await TestModule(manifest: manifest, validated: false)
        #expect(throws: NativeModuleError.missingCapabilities(["x-missing"])) {
            try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context)
        }
        #expect(!fixture.isLoaded)
    }

    /// The binary exports flow_module_v0, but the manifest says ABI 1, which Flow has no adapter for.
    @Test func refusesAnUnsupportedABIBeforeLoading() async throws {
        var manifest = TestModule.manifest
        manifest["abi"] = 1
        let fixture = try await TestModule(manifest: manifest, validated: false)
        #expect(throws: NativeModuleError.unsupportedABI(1)) {
            try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context)
        }
        #expect(!fixture.isLoaded)
    }

    @Test func failsWithoutASupportedEntry() async throws {
        let fixture = try await TestModule(source: """
        #include <stdint.h>
        __attribute__((visibility("default"))) int32_t flow_module_v1(const void *host, void *module, void *error) {
            (void)host; (void)module; (void)error;
            return 0;
        }
        """, validated: false)
        let module = NativeModule(bundle: fixture.bundle)
        #expect(throws: NativeModuleError.noEntryPoint(["flow_module_v0"])) { try module.activate(RecordingComponentRegistrar().context) }
        // The image stays loaded, and the failure with it.
        #expect(fixture.isLoaded)
        #expect(throws: NativeModuleError.noEntryPoint(["flow_module_v0"])) { try module.activate(RecordingComponentRegistrar().context) }
    }

    /// A struct registered with `size` 0 is refused with how to fix it.
    @Test func registeringAStructWithoutSizeFails() {
        let registry = NativeRegistry(
            moduleID: "com.example.synthetic", capabilities: NativeHost.capabilities, uses: NativeHost.capabilities,
            lifetime: .passRetained(ModuleLifetime()), releases: MainThreadRelease()
        )
        var info = FlowComponentInfo.empty()
        var factory = FlowMediaSourceFactory()
        let (code, message) = withModuleError { registry.vtable.pointee.register_media_source(registry.vtable.pointee.ctx, &info, &factory, $0) }
        #expect(code == FLOW_ERROR_FAILED)
        #expect(message == "FlowMediaSourceFactory.size is 0; set it to sizeof(FlowMediaSourceFactory)")
    }

    @Test func errorsNameTheirCode() {
        #expect(NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks x").description == "Flow lacks x (incompatible)")
        #expect(NativeModuleError.failed(code: FLOW_ERROR_RESET_REQUIRED, message: "").description == "error reset_required")
        #expect(NativeModuleError.failed(code: -9, message: "odd").description == "odd (-9)")
    }

    @Test func entryFailureIsKept() async throws {
        let fixture = try await TestModule()
        let capabilities = NativeHost.capabilities.subtracting([FLOW_CAP_MEDIA_DEMUXER])
        let failure = NativeModuleError.failed(code: FLOW_ERROR_INCOMPATIBLE, message: "Flow lacks media.demuxer")
        for _ in 0..<2 {
            #expect(throws: failure) {
                try NativeModule(bundle: fixture.bundle, capabilities: capabilities).activate(RecordingComponentRegistrar().context)
            }
        }
        #expect(fixture.counter("entry") == 1)
        #expect(fixture.counter("activate") == 0)
        #expect(fixture.counter("host_capabilities") == Int64(capabilities.count))
        #expect(fixture.text("module_id") == "com.example.synthetic")
    }

    @Test func activateFailureThrows() async throws {
        let fixture = try await TestModule(defines: ["TEST_ACTIVATE_FAILS"])
        let registrar = RecordingComponentRegistrar()
        #expect(throws: NativeModuleError.failed(code: FLOW_ERROR_FAILED, message: "activation failed on purpose")) {
            try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        }
        #expect(fixture.registerAgain() == FLOW_ERROR_REVOKED)
    }

    @Test func unloadableBinaryThrows() async throws {
        let fixture = try await TestModule()
        try Data("not a dylib".utf8).write(to: fixture.bundle.binary)
        #expect {
            try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context)
        } throws: { error in
            guard case .unloadable(let message) = error as? NativeModuleError else { return false }
            return message.contains(fixture.bundle.binary.lastPathComponent)
        }
    }

    @Test func noBundleThrows() {
        #expect(throws: NativeModuleError.noBundle) { try NativeModule().activate(RecordingComponentRegistrar().context) }
    }

    /// Flow's refusal reaches the module, which keeps and destroys its factories itself.
    @Test(arguments: [
        (RegistrationError.duplicate("x"), FLOW_ERROR_DUPLICATE),
        (RegistrationError.revoked, FLOW_ERROR_REVOKED),
        (RegistrationError.unavailable("x"), FLOW_ERROR_FAILED),
    ])
    func registrationErrorsReachTheModule(_ error: RegistrationError, _ code: Int32) async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        let rejecting = RejectingComponentRegistry(error: error)
        try NativeModule(bundle: fixture.bundle).activate(ModuleContext(
            components: rejecting, vocabulary: registrar.vocabulary, player: registrar.context.player
        ))
        #expect(fixture.counter("register_demuxer") == Int64(code))
        #expect(fixture.counter("factory_destroy") == 5)
    }

    @Test func factoriesAreDestroyedOnceFlowLetsGo() async throws {
        let fixture = try await TestModule()
        do {
            let registrar = RecordingComponentRegistrar()
            let module = NativeModule(bundle: fixture.bundle)
            try module.activate(registrar.context)
            module.deactivate()
            #expect(fixture.counter("factory_destroy") == 0)
        }
        #expect(fixture.counter("factory_destroy") == 5)
        #expect(fixture.counter("module_destroy") == 0, "Deactivated, not retired")
    }

    /// FlowModule.destroy runs once, after the module is retired and deactivated and Flow let go of every factory,
    /// object, and reference made from it; Flow calls nothing of the module afterwards, and the image is not activated
    /// again.
    @Test func destroyRunsOnceNothingOfTheModuleIsInUse() async throws {
        let fixture = try await TestModule()
        let module = NativeModule(bundle: fixture.bundle)
        var registrar: RecordingComponentRegistrar? = RecordingComponentRegistrar()
        try module.activate(#require(registrar).context)
        let url = try #require(URL(string: "test://media"))
        var demuxer: (any Demuxer)? = try registrar?.demuxers.first?.make(#require(registrar?.mediaSources.first).open(url), opener: NoMediaOpener())
        demuxer?.setEnabledTracks([0])
        var packet = try demuxer?.readPacket()
        #expect(packet?.owner != nil)
        module.deactivate()
        LoadedImage.retire(fixture.bundle)
        registrar = nil
        #expect(fixture.counter("module_destroy") == 0, "The demuxer holds its factory")
        demuxer = nil
        #expect(fixture.counter("factory_destroy") == 5)
        #expect(fixture.counter("module_destroy") == 0, "The packet holds its reference")
        packet = nil
        #expect(fixture.counter("packet_release") == 1)
        #expect(fixture.counter("module_destroy") == 1)

        LoadedImage.retire(fixture.bundle)
        #expect(throws: NativeModuleError.retired) { try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context) }
        #expect(fixture.registerAgain() == FLOW_ERROR_REVOKED, "The registry the module kept")
        #expect(fixture.counter("entry") == 1)
        #expect(fixture.counter("module_destroy") == 1)
        #expect(fixture.counter("used_after_destroy") == 0)
    }

    /// Retired while two players have the image active: FlowModule.destroy waits for the last to deactivate, and runs
    /// once.
    @Test(.timeLimit(.minutes(1))) func retiredWhileActiveDestroysAfterTheLastDeactivate() async throws {
        let fixture = try await TestModule()
        let first = NativeModule(bundle: fixture.bundle)
        let second = NativeModule(bundle: fixture.bundle)
        do {
            let registrars = [RecordingComponentRegistrar(), RecordingComponentRegistrar()]
            try first.activate(registrars[0].context)
            try second.activate(registrars[1].context)
            first.deactivate()
            LoadedImage.retire(fixture.bundle)
            LoadedImage.retire(fixture.bundle)
            #expect(fixture.counter("module_destroy") == 0)
            second.deactivate()
            #expect(fixture.counter("module_destroy") == 0, "The registrars hold the factories")
        }
        #expect(fixture.counter("module_destroy") == 1)
        #expect(fixture.counter("used_after_destroy") == 0)
    }

    /// Retiring holds for one binary: an upgrade, at a new `<version>/` path, loads and runs its entry point.
    @Test func upgradeLoadsAfterTheOldVersionRetired() async throws {
        let old = try await TestModule()
        let module = NativeModule(bundle: old.bundle)
        try module.activate(RecordingComponentRegistrar().context)
        module.deactivate()
        LoadedImage.retire(old.bundle)
        #expect(old.counter("module_destroy") == 1)

        let new = try await TestModule()
        try NativeModule(bundle: new.bundle).activate(RecordingComponentRegistrar().context)
        #expect(new.counter("entry") == 1)
        #expect(new.counter("activate") == 1)
        #expect(new.counter("module_destroy") == 0)
    }

    @Test func storageIsTheModulesDirectory() async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(registrar.context)
        #expect(fixture.text("storage") == registrar.storage.url.path(percentEncoded: false))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: registrar.storage.url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func storageFailsWithoutOne() async throws {
        let fixture = try await TestModule()
        let registrar = RecordingComponentRegistrar()
        try NativeModule(bundle: fixture.bundle).activate(ModuleContext(
            components: registrar, vocabulary: registrar.vocabulary, player: registrar.context.player
        ))
        #expect(fixture.text("storage").isEmpty)
    }

    @Test func logsUnderTheModuleID() async throws {
        let fixture = try await TestModule()
        let start = Date()
        try NativeModule(bundle: fixture.bundle).activate(RecordingComponentRegistrar().context)
        let messages = try await flowLogMessages(category: "com.example.synthetic", since: start)
        #expect(messages.contains("synthetic module activated"))
        #expect(messages.contains { $0.hasPrefix("activated in ") }, "How long activate took")
    }
}

/// Throws `error` for every registration.
@MainActor
final class RejectingComponentRegistry: ComponentRegistry {
    let error: RegistrationError

    init(error: RegistrationError) {
        self.error = error
    }

    func register(_ factory: any MediaSourceFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any DemuxerFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any VideoDecoderFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any AudioDecoderFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any SubtitleDecoderFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any SubtitleRendererFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any AudioOutputFactory) throws(RegistrationError) { throw error }
    func register(_ factory: any PresenterFactory) throws(RegistrationError) { throw error }
    func register(_ runtime: any NodeRuntime) throws(RegistrationError) { throw error }
    func register(_ node: any RenderNode) throws(RegistrationError) { throw error }
    func unregister(_ node: any RenderNode) throws(RegistrationError) { throw error }
    func register(_ type: any NodeType) throws(RegistrationError) { throw error }
    func unregister(_ type: any NodeType) throws(RegistrationError) { throw error }
}
