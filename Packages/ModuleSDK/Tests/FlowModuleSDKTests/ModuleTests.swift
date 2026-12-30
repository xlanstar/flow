import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Metal
import Testing

/// Registers against Flow's rules and logs each result: video twice under one id, subtitles outside `uses`. Keeps its
/// registry, as a module may.
final class RuleModule: FlowModule {
    static let uses: Set<Capability> = [.mediaDemuxer, .videoDecoder, .audioDecoder]
    @MainActor static var registry: ComponentRegistry?

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        Self.registry = components
        log("demuxer") { try components.register(SampleDemuxerFactory(host: host)) }
        log("video") { try components.register(SampleVideoDecoderFactory(host: host)) }
        log("video again") { try components.register(SampleVideoDecoderFactory(host: host)) }
        log("audio") { try components.register(SampleAudioDecoderFactory()) }
        log("subtitle") { try components.register(SampleSubtitleDecoderFactory()) }
    }

    private func log(_ what: String, _ register: () throws -> Void) {
        do {
            try register()
            host.log(.info, "\(what): ok")
        } catch {
            host.log(.info, "\(what): \(error)")
        }
    }
}

/// Uses the default `uses` and registers one component of each kind, under ids written out as a module may.
final class EveryKindModule: FlowModule {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        try components.register(SampleSourceFactory())
        try components.register(SampleDemuxerFactory(host: host))
        try components.register(SampleVideoDecoderFactory(host: host))
        try components.register(SampleAudioDecoderFactory())
        try components.register(SampleSubtitleDecoderFactory())
        try components.register(SampleBrokenNode(host: host))
    }
}

/// Keeps the host it was made with.
final class HostModule: FlowModule {
    @MainActor static var host: ModuleHost?

    init(host: ModuleHost) {
        Self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {}
}

/// Fails to activate.
final class FailingModule: FlowModule {
    static let uses: Set<Capability> = []

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        throw CocoaError(.featureUnsupported)
    }
}

/// Activates only if the host has resources.
final class ResourcesModule: FlowModule {
    static let uses: Set<Capability> = []

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        _ = try host.resourcesDirectory()
    }
}

@MainActor
struct ModuleTests {
    @Test func entryListsUsesAndSeesItsIDAndFlowsCapabilities() throws {
        let host = try TestHost(SampleModule.self)
        #expect(host.uses == Capability.all.union(["x-unknown-to-flow"]))
        #expect(host.logs == [
            TestHost.LogEntry(.info, "module_id com.example.sample"), TestHost.LogEntry(.info, "host_capabilities \(Capability.all.count)"),
        ])
        #expect(!host.isActive)
    }

    @Test func moduleIDComesFromTheManifestAboveTheTest() throws {
        #expect(try TestHost(SampleModule.self).moduleID == "com.example.sample")
        let file = URL(filePath: "/\(UUID().uuidString)/Tests.swift")
        #expect(throws: ModuleError(.failed, "no flowmodule.json above \(file.path(percentEncoded: false)); pass moduleID")) {
            try TestHost.manifestModuleID(above: file)
        }
    }

    /// The process's own `flow_module_v0`, as a C target's tests load it.
    @Test func exportedEntryPointLoads() throws {
        let host = try TestHost()
        #expect(host.moduleID == sampleModuleID)
        #expect(host.uses == SampleModule.uses)
    }

    @Test func defaultUsesRegistersEveryKind() throws {
        #expect(EveryKindModule.uses == Capability.all)
        let host = try TestHost(EveryKindModule.self)
        try host.activate()
        #expect(host.mediaSource("source") != nil)
        #expect(host.demuxer("demuxer") != nil)
        #expect(host.videoDecoder("video") != nil)
        #expect(host.audioDecoder("audio") != nil)
        #expect(host.subtitleDecoder("subtitle") != nil)
        #expect(host.displayNode("broken") != nil)
        #expect(host.mediaSource("other") == nil)
    }

    /// A manifest whose id the module's component ids do not start with fails the activation.
    @Test func manifestAndModuleMustAgree() throws {
        let host = try TestHost(EveryKindModule.self, moduleID: "com.example.zebra")
        let expected = #"component id "com.example.sample.source" must start with "com.example.zebra." (the manifest's id and a dot)"#
        #expect(throws: ModuleError(.failed, expected)) { try host.activate() }
    }

    @Test func componentIDsStartWithTheModulesID() throws {
        _ = try TestHost(HostModule.self, moduleID: "com.example.hello")
        #expect(HostModule.host?.componentID("source") == "com.example.hello.source")
    }

    /// One `.metallib`, as `FlowMetalLibrary` compiles, loads without a name; none, or several without one, fail with
    /// the path and the files.
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func shaderLibraryIsTheBundles() throws {
        let resources = try SampleResources()
        let device = try #require(MTLCreateSystemDefaultDevice())
        _ = try TestHost(HostModule.self, moduleID: "com.example.hello", resources: resources.directory)
        let host = try #require(HostModule.host)
        let path = resources.directory.path(percentEncoded: false)
        #expect(try host.makeShaderLibrary(device: device).makeFunction(name: "flow_invert") != nil)
        #expect(try host.makeShaderLibrary(device: device, named: "Invert").makeFunction(name: "flow_invert") != nil)
        #expect(throws: ModuleError(.failed, "no Zebra.metallib in \(path) (has Invert.metallib)")) {
            try host.makeShaderLibrary(device: device, named: "Zebra")
        }
        try FileManager.default.copyItem(at: resources.library, to: resources.directory.appending(path: "Other.metallib"))
        #expect(throws: ModuleError(.failed, "\(path) has Invert.metallib, Other.metallib; pass a name")) {
            try host.makeShaderLibrary(device: device)
        }
        for name in ["Invert", "Other"] {
            try FileManager.default.removeItem(at: resources.directory.appending(path: "\(name).metallib"))
        }
        #expect(throws: ModuleError(.failed, "no .metallib in \(path)")) { try host.makeShaderLibrary(device: device) }
    }

    @Test func errorsNameTheirCode() {
        #expect("\(ModuleError(.incompatible, "Flow lacks x"))" == "Flow lacks x (incompatible)")
        #expect("\(ModuleError(.resetRequired, "lost"))" == "lost (reset_required)")
        #expect("\(ModuleError(ModuleError.Code(rawValue: -9), "odd"))" == "odd (-9)")
    }

    @Test func entryFailureCarriesTheModulesCodeAndMessage() {
        #expect(throws: ModuleError(.incompatible, "Flow lacks media.demuxer")) {
            try TestHost(SampleModule.self, capabilities: [.videoDecoder])
        }
    }

    @Test func activateRegistersEveryComponent() throws {
        let host = try TestHost(SampleModule.self)
        try host.activate()
        #expect(host.mediaSources.map(\.id) == ["com.example.sample.source"])
        #expect(host.mediaSources.first?.schemes == ["test", "test2"])
        #expect(host.demuxers.map(\.id) == ["com.example.sample.demuxer"])
        #expect(host.videoDecoders.map(\.id) == ["com.example.sample.video"])
        #expect(host.audioDecoders.map(\.id) == ["com.example.sample.audio"])
        #expect(host.subtitleDecoders.map(\.id) == ["com.example.sample.subtitle"])
        #expect(host.displayNodes.map(\.id) == ["invert", "probe", "sampler", "broken"].map { "com.example.sample.\($0)" })
        #expect(host.properties == [sampleStrength])
        #expect(host.nodeTypes.map(\.id) == [
            "com.example.sample.inversion", "com.example.sample.frame-inversion", "com.example.sample.frame-blend",
        ])
        for name in [
            "source", "demuxer", "video", "audio", "subtitle", "strength", "inversion", "frame_inversion", "frame_blend", "invert",
            "probe", "sampler", "broken",
        ] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, "register_\(name) 0")), "\(name)")
        }
        #expect(host.logs.contains(TestHost.LogEntry(.default, "synthetic module activated")))
    }

    /// Only ids that start with the module's id and a dot: `com.example.samp` is a prefix of the sample's ids without one.
    @Test(arguments: ["com.example.other", "com.example.samp"])
    func registersOnlyIDsUnderTheModulesID(_ moduleID: String) throws {
        let host = try TestHost(SampleModule.self, moduleID: moduleID)
        try host.activate()
        #expect(host.mediaSources.isEmpty)
        #expect(host.displayNodes.isEmpty)
        #expect(host.properties.isEmpty)
        #expect(host.nodeTypes.isEmpty)
        for name in ["source", "strength", "inversion", "frame_inversion", "frame_blend", "invert", "broken"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, "register_\(name) -1")))
        }
        #expect(host.logs.last { $0.message.hasPrefix("register_failure") }?.message
            == #"register_failure component id "com.example.sample.broken" must start with "\#(moduleID)." (the manifest's id and a dot)"#)
    }

    @Test func registersOnlyCapabilitiesFlowLists() throws {
        let host = try TestHost(SampleModule.self, capabilities: Capability.all.subtracting([.audioDecoder]))
        try host.activate()
        #expect(host.audioDecoders.isEmpty)
        #expect(host.videoDecoders.count == 1)
        #expect(host.logs.contains(TestHost.LogEntry(.info, "register_audio -5")))
        #expect(host.logs.contains(TestHost.LogEntry(.info, "register_failure Flow lacks audio.decoder")))
    }

    @Test func registrationFollowsFlowsRules() throws {
        let host = try TestHost(RuleModule.self)
        try host.activate()
        #expect(host.logs.map(\.message) == [
            "demuxer: ok",
            "video: ok",
            "video again: ok",
            "audio: ok",
            "subtitle: subtitle.decoder is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES) (incompatible)",
        ])
        // As in Flow, factory ids need not be unique.
        #expect(host.videoDecoders.count == 2)

        host.deactivate()
        #expect(host.demuxers.isEmpty)
        #expect(throws: ModuleError(.revoked, "the module is deactivated")) {
            try RuleModule.registry?.register(SampleAudioDecoderFactory())
        }
        #expect(host.audioDecoders.isEmpty)
    }

    @Test func activateFailureCarriesTheModulesError() throws {
        let host = try TestHost(FailingModule.self)
        #expect(throws: ModuleError.self) { try host.activate() }
        #expect(!host.isActive)
    }

    @Test func reactivationRegistersAgain() throws {
        let host = try TestHost(SampleModule.self)
        try host.activate()
        host.deactivate()
        #expect(host.videoDecoders.isEmpty)
        #expect(host.logs.contains(TestHost.LogEntry(.info, "deactivate")))
        try host.activate()
        #expect(host.videoDecoders.count == 1)
    }

    @Test func storageDirectoryIsTheHosts() throws {
        let storage = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storage) }
        let host = try TestHost(SampleModule.self, storage: storage)
        try host.activate()
        #expect(host.logs.contains(TestHost.LogEntry(.info, "storage \(storage.path(percentEncoded: false))")))
        #expect(FileManager.default.fileExists(atPath: storage.path(percentEncoded: false)))

        let without = try TestHost(SampleModule.self)
        try without.activate()
        #expect(!without.logs.contains { $0.message.hasPrefix("storage") })
    }

    @Test func resourcesDirectoryFailsWithoutResources() throws {
        let host = try TestHost(ResourcesModule.self, moduleID: "com.example.resources")
        #expect(throws: ModuleError(.failed, "the bundle has no Contents/Resources")) { try host.activate() }
    }

    /// Destroyed only once retired and every object made from the module is released; the module's `deinit` runs then.
    @Test func retiredModuleIsDestroyedAfterItsObjects() throws {
        let host = try TestHost(SampleModule.self)
        try host.activate()
        var demuxer: TestDemuxer? = try host.demuxers[0].make(host.mediaSources[0].open(#require(URL(string: "test://media"))))
        demuxer?.setEnabledTracks([0])
        var packet = try demuxer?.readPacket()
        #expect(host.liveReferences == 1)
        host.retire()
        #expect(!host.isActive)
        #expect(!host.isDestroyed)
        demuxer = nil
        #expect(!host.isDestroyed)
        packet = nil
        #expect(packet == nil)
        #expect(host.liveReferences == 0)
        #expect(host.isDestroyed)
        #expect(host.logs.last == TestHost.LogEntry(.info, "module_destroy"))
        #expect(throws: ModuleError(.failed, "the module is retired")) { try host.activate() }
    }
}
