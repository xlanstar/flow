import Darwin
import FlowExternal
import FlowMedia
import FlowMetal
import FlowModuleABI
import FlowModuleAPI
import FlowModuleFormat
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Metal
import Synchronization

/// How a scenario ended.
enum Outcome: Equatable, Codable {
    case passed
    /// The module does not use a capability the scenario needs, there is no Metal 4 GPU, or activating failed before.
    case skipped(String)
    case failed(String)
    /// Failed in an `activate` step that expected no error: later scenarios that activate are skipped.
    case activationFailed(String)
}

/// Runs scenarios on copies of one module bundle: Flow keeps a loaded image, and its entry point runs once.
@MainActor
struct ScenarioRunner {
    /// The bundle's directory.
    let bundle: URL
    /// The copy's dylibs are symlinks to the bundle's, for a process that loads one copy: the system checks a new file's
    /// signature at its first load, 25 ms to hundreds, which every copied dylib would pay. Flow keys the image by the
    /// resolved path, so not for copies loaded in one process.
    var linksDylibs = false
    /// Where the copies and their `ModuleContext.storage` go.
    var directory = FileManager.default.temporaryDirectory

    func run(_ scenario: Scenario) async -> Outcome {
        let copy = directory.appending(path: "conformance-\(UUID().uuidString).flowmodule", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: copy) }
        let session: ScenarioSession
        do {
            try FileManager.default.copyItem(at: bundle, to: copy)
            if linksDylibs { try linkDylibs(into: copy) }
            let id = try ModuleBundle(at: bundle).manifest.id
            if let change = scenario.manifest { try Self.apply(change, to: copy, id: id) }
            session = try ScenarioSession(
                bundle: ModuleBundle(at: copy),
                id: id,
                capabilities: NativeHost.capabilities.subtracting(scenario.without ?? []),
                storage: directory
            )
        } catch {
            return .failed("copying the module: \(error)")
        }
        for (index, step) in scenario.steps.enumerated() {
            if let uses = session.uses {
                if let missing = Self.missing(scenario.uses, from: uses) { return .skipped("the module does not use \(missing)") }
                if Self.missing(step.uses, from: uses) != nil { continue }
            }
            do {
                try await session.perform(step)
            } catch let skip as SkippedStep {
                return .skipped(skip.reason)
            } catch {
                let reason = "step \(index + 1) (\(step.do.rawValue)): \(error)"
                return session.activationFailed ? .activationFailed(reason) : .failed(reason)
            }
        }
        return .passed
    }

    /// Replaces the copy's `Contents/MacOS/` and `Contents/Frameworks/` files with symlinks to the bundle's.
    private func linkDylibs(into copy: URL) throws {
        let files = FileManager.default
        for directory in ["Contents/MacOS", "Contents/Frameworks"] {
            for name in (try? files.contentsOfDirectory(atPath: bundle.appending(path: directory).path)) ?? [] {
                let original = bundle.appending(path: "\(directory)/\(name)")
                guard (try? original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let linked = copy.appending(path: "\(directory)/\(name)")
                try files.removeItem(at: linked)
                try files.createSymbolicLink(at: linked, withDestinationURL: original)
            }
        }
    }

    private static func missing(_ needed: [String]?, from uses: Set<String>) -> String? {
        let missing = (needed ?? []).filter { !uses.contains($0) }
        return missing.isEmpty ? nil : missing.joined(separator: ", ")
    }

    private static func apply(_ change: Scenario.ManifestChange, to bundle: URL, id: String) throws {
        let url = bundle.appending(path: "Contents/flowmodule.json")
        guard var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw ScenarioFailure("flowmodule.json is not an object")
        }
        if let newID = change.id { manifest["id"] = newID.replacingOccurrences(of: "{id}", with: id) }
        if let requires = change.requires { manifest["requires"] = requires }
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
    }
}

/// What failed in a step.
struct ScenarioFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// Ends the scenario as skipped.
private struct SkippedStep: Error {
    let reason: String
}

/// One scenario's module copy, and what Flow holds of it.
@MainActor
private final class ScenarioSession {
    let bundle: ModuleBundle
    /// The original manifest id, for `{id}`.
    let id: String
    let capabilities: Set<String>
    /// Every activation's `ModuleContext.storage`: Flow keeps one per module, and the host its first path.
    let storage: TemporaryModuleStorage
    private var module: NativeModule?
    private var registrar: RecordingComponentRegistrar?
    /// An `activate` step that expected no error threw.
    private(set) var activationFailed = false
    /// The ids the activation before the last registered, by capability.
    private var previousRegistrations: [String: [String]]?
    /// The type of the last `make`, and the nodes it made.
    private var made: (type: any NodeType, nodes: [any RenderNode])?

    init(bundle: ModuleBundle, id: String, capabilities: Set<String>, storage: URL) {
        self.bundle = bundle
        self.id = id
        self.capabilities = capabilities
        self.storage = TemporaryModuleStorage(in: storage)
    }

    /// `FlowModule.uses`, once the entry point succeeded.
    var uses: Set<String>? {
        LoadedImage.loaded(bundle)?.uses
    }

    func perform(_ step: ScenarioStep) async throws {
        var problems: [String] = []
        let failure: String?
        do {
            try await act(step)
            failure = nil
        } catch let skip as SkippedStep {
            throw skip
        } catch let problem as ScenarioFailure {
            throw problem
        } catch {
            failure = String(describing: error)
            activationFailed = step.do == .activate && step.error == nil
        }
        if failure != step.error.map(expand) {
            problems.append("failed with \(failure.map { "\"\($0)\"" } ?? "nothing"), expected \(step.error.map { "\"\(expand($0))\"" } ?? "nothing")")
        }
        if let loaded = step.loaded, loaded != isLoaded {
            problems.append(loaded ? "the binary is not loaded" : "the binary is loaded")
        }
        problems += checkRegistered(step.registered ?? [:]) + checkRegistrations(step)
        for (name, expected) in (step.counters ?? [:]).sorted(by: { $0.key < $1.key }) {
            let value = try counter(name)
            if value != expected.value { problems.append("counter \(name) is \(value), expected \(expected.value)") }
        }
        for (name, expected) in (step.texts ?? [:]).sorted(by: { $0.key < $1.key }) {
            let value = try text(name)
            if value != expand(expected) { problems.append("text \(name) is \"\(value)\", expected \"\(expand(expected))\"") }
        }
        guard problems.isEmpty else { throw ScenarioFailure(problems.joined(separator: "; ")) }
    }

    private func act(_ step: ScenarioStep) async throws {
        switch step.do {
        case .check:
            break
        case .activate:
            if self.registrar != nil { previousRegistrations = registrations }
            made = nil
            let registrar = RecordingComponentRegistrar(storage: storage)
            // Also when activate fails, so `registered` sees what this activation registered.
            self.registrar = registrar
            let module = NativeModule(bundle: bundle, capabilities: capabilities)
            try module.activate(registrar.context)
            self.module = module
        case .deactivate:
            module?.deactivate()
            module = nil
        case .registerAgain, .registerNodeAgain:
            let name = step.do == .registerAgain ? "flow_test_register_again" : "flow_test_register_node_again"
            let result = try symbol(name, as: (@convention(c) () -> Int32).self)()
            if let expected = step.result, Int64(result) != expected.value {
                throw ScenarioFailure("\(name)() returned \(result), expected \(expected.value)")
            }
        case .play:
            try play(step)
        case .make:
            try await make(step)
        case .update:
            try update(step)
        case .render:
            try render(step)
        case .filter:
            try await filter(step)
        case .prepare:
            try await prepareNodes()
        case .encode:
            try await encodeNodes()
        case .encodeFrameNodes:
            try await encodeFrameNodes()
        case .retire:
            try await retire(step)
        }
    }

    // MARK: Actions

    private func play(_ step: ScenarioStep) throws {
        guard let registrar, let sources = registrar.mediaSources.first, let demuxers = registrar.demuxers.first else {
            throw ScenarioFailure("no media source or demuxer registered")
        }
        guard let url = step.url.flatMap(URL.init(string:)) else { throw ScenarioFailure("play needs a url") }
        let demuxer = try demuxers.make(sources.open(url), opener: ModuleOpener(factory: sources))
        demuxer.setEnabledTracks(Set(demuxer.tracks.map(\.index)))
        let frames = CountingFrameSink()
        let pcm = CountingPCMSink()
        let decoders = try TrackDecoders(demuxer.tracks, registrar: registrar, frames: frames, pcm: pcm)
        var events: [SubtitleEvent] = []
        var packets = [Int](repeating: 0, count: demuxer.tracks.count)
        while let packet = try demuxer.readPacket() {
            guard packets.indices.contains(packet.trackIndex) else { throw ScenarioFailure("a packet of track \(packet.trackIndex)") }
            packets[packet.trackIndex] += 1
            try decoders.video[packet.trackIndex]?.decode(packet)
            try decoders.audio[packet.trackIndex]?.decode(packet)
            try decoders.subtitles[packet.trackIndex]?.decode(packet, into: &events)
        }
        for decoder in decoders.video.values {
            try decoder.drain()
        }
        for decoder in decoders.audio.values {
            try decoder.drain()
        }
        let problems = [
            Self.mismatch("packets", packets, step.packets),
            Self.mismatch("frames", frames.count, step.frames),
            Self.mismatch("PCM frames", pcm.frames, step.pcmFrames),
            Self.mismatch("subtitle events", events.count, step.events),
        ].compactMap(\.self)
        guard problems.isEmpty else { throw ScenarioFailure(problems.joined(separator: "; ")) }
    }

    private static func mismatch<Value: Equatable>(_ name: String, _ value: Value, _ expected: Value?) -> String? {
        guard let expected, value != expected else { return nil }
        return "\(name) \(value), expected \(expected)"
    }

    private func render(_ step: ScenarioStep) throws {
        guard let name = step.node, let input = step.input.flatMap(Self.color) else { throw ScenarioFailure("render needs a node and an input") }
        let nodeID = "\(id).\(name)"
        let nodes = (registrar?.renderNodes ?? []) + (made?.nodes ?? [])
        let found = nodes.first { $0.descriptor.id == nodeID }
        guard let node = found as? any ShaderNode, node is any Metal4ShaderNode || node is any Metal4SamplerNode else {
            throw ScenarioFailure("no Metal 4 node \(nodeID) registered or made")
        }
        let runner: NodePassRunner
        do {
            runner = try NodePassRunner()
        } catch {
            throw SkippedStep(reason: "no Metal 4 GPU")
        }
        let size = PixelSize(width: 4, height: 4)
        let spec = NodeSpec(texture: TextureSpec(size: size, pixelFormat: .rgba16Float))
        let source = try runner.texture(width: 4, height: 4) { _, _ in input }
        let target = try runner.texture(width: 4, height: 4)
        let textures = try node.configure(input: spec, context: NodeContext(hook: .main, scaledSize: size))
        if let sampler = node as? any Metal4SamplerNode {
            let pipeline = try runner.samplerPipeline(sampler)
            runner.encodeUniforms(sampler, state: textures.state)
            var failure: (any Error)?
            try runner.run(textures: [source, target], residencySet: sampler.residencySet) { encoder in
                do { try runner.dispatchSampler(pipeline, encoder, input: source, output: target) } catch { failure = error }
            }
            if let failure { throw failure }
        } else if let shader = node as? any Metal4ShaderNode {
            try shader.prepare(device: runner.device)
            try runner.run(textures: [source, target]) { encoder in
                shader.encode(encoder, pass: runner.pass(input: source, output: target, state: textures.state))
            }
        }
        guard let expected = step.output.flatMap(Self.color) else { return }
        let drawn = runner.pixels(of: target)
        if let pixel = drawn.first(where: { pixel in
            let error = pixel - expected
            return max(error.max(), -error.min()) > 1e-3
        }) {
            throw ScenarioFailure("drew \(pixel), expected \(expected)")
        }
    }

    private func prepareNodes() async throws {
        let nodes = try await allNodes()
        guard !nodes.isEmpty else { return }
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw SkippedStep(reason: "no Metal 4 GPU") }
        let spec = NodeSpec(texture: TextureSpec(size: PixelSize(width: 64, height: 64), pixelFormat: .rgba16Float))
        for node in nodes {
            guard case .display(let hook) = node.descriptor.placement else { continue }
            do {
                _ = try node.configure(input: spec, context: NodeContext(hook: hook, scaledSize: PixelSize(width: 128, height: 128)))
                if let sampler = node as? any Metal4SamplerNode { _ = try sampler.prepare(device: device) }
                try (node as? any Metal4ShaderNode)?.prepare(device: device)
            } catch {
                throw ScenarioFailure("\(node.descriptor.id): \(error)")
            }
        }
    }

    private func encodeNodes() async throws {
        let nodes = try await allNodes()
        guard !nodes.isEmpty else { return }
        let runner: NodePassRunner
        do {
            runner = try NodePassRunner()
        } catch {
            throw SkippedStep(reason: "no Metal 4 GPU")
        }
        // Metal's debug layer allocates in every call.
        let countsAllocations = !["MTL_DEBUG_LAYER", "MTL_SHADER_VALIDATION"].contains { ProcessInfo.processInfo.environment[$0] == "1" }
        // Flow binds a node's bindings, which this pass cannot make.
        for node in nodes where node.descriptor.bindings.isEmpty {
            guard case .display(let hook) = node.descriptor.placement else { continue }
            do {
                try runner.encodeFrame(node, hook: hook, countsAllocations: countsAllocations)
            } catch {
                throw ScenarioFailure("\(node.descriptor.id): \(error)")
            }
        }
    }

    private func encodeFrameNodes() async throws {
        for type in registrar?.nodeTypes ?? [] where type.graph == .frame {
            do {
                _ = try await FrameSegmentRunner.run(Self.make(type, [:]), input: [0.5, 0.5, 0.5])
            } catch NodePassRunner.RunnerError.noMetal4 {
                throw SkippedStep(reason: "no Metal 4 GPU")
            } catch {
                throw ScenarioFailure("\(type.id): \(error)")
            }
        }
    }

    private func retire(_ step: ScenarioStep) async throws {
        guard let image = LoadedImage.loaded(bundle) else { throw ScenarioFailure("the module is not loaded") }
        weak let lifetime = image.lifetime
        guard lifetime != nil else { throw ScenarioFailure("already retired") }
        module?.deactivate()
        module = nil
        LoadedImage.retire(bundle)
        registrar = nil
        made = nil
        // Flow releases display nodes on the main thread's run loop.
        let deadline = ContinuousClock.now + .seconds(2)
        while lifetime != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if let destroyed = step.destroyed, destroyed != (lifetime == nil) {
            throw ScenarioFailure(destroyed
                ? "FlowModule.destroy did not run once Flow let go of everything: the module still holds a FlowRef it made"
                : "FlowModule.destroy ran")
        }
    }

    // MARK: Checks

    /// The ids of the components of `capability` the last activation registered.
    private func registeredIDs(_ capability: String) -> [String]? {
        let registrar = registrar
        return switch capability {
        case FLOW_CAP_MEDIA_SOURCE: registrar?.mediaSources.map(\.id) ?? []
        case FLOW_CAP_MEDIA_DEMUXER: registrar?.demuxers.map(\.id) ?? []
        case FLOW_CAP_VIDEO_DECODER: registrar?.videoDecoders.map(\.id) ?? []
        case FLOW_CAP_AUDIO_DECODER: registrar?.audioDecoders.map(\.id) ?? []
        case FLOW_CAP_SUBTITLE_DECODER: registrar?.subtitleDecoders.map(\.id) ?? []
        case FLOW_CAP_DISPLAY_NODE: registrar?.renderNodes.map(\.descriptor.id) ?? []
        case FLOW_CAP_VOCABULARY_PROPERTY: registrar?.vocabulary.properties.map(\.name) ?? []
        case FLOW_CAP_NODE_TYPE: registrar?.nodeTypes.map(\.id) ?? []
        default: nil
        }
    }

    /// The ids the last activation registered, by capability.
    private var registrations: [String: [String]] {
        let capabilities = [
            FLOW_CAP_MEDIA_SOURCE, FLOW_CAP_MEDIA_DEMUXER, FLOW_CAP_VIDEO_DECODER, FLOW_CAP_AUDIO_DECODER, FLOW_CAP_SUBTITLE_DECODER,
            FLOW_CAP_DISPLAY_NODE, FLOW_CAP_VOCABULARY_PROPERTY, FLOW_CAP_NODE_TYPE,
        ]
        return Dictionary(uniqueKeysWithValues: capabilities.map { ($0, registeredIDs($0) ?? []) })
    }

    /// `refused` and `registersAsBefore`.
    private func checkRegistrations(_ step: ScenarioStep) -> [String] {
        var problems: [String] = []
        let refusals = LoadedImage.loaded(bundle)?.refusals ?? []
        if let refused = step.refused?.map(expand), refused != refusals {
            // Joined, not an array's description, which escapes the messages' quotes.
            let list = { (items: [String]) in items.isEmpty ? "none" : items.joined(separator: "; ") }
            problems.append("Flow refused \(list(refusals)), expected \(list(refused))")
        }
        if step.registersAsBefore == true, registrations != previousRegistrations {
            problems.append("registered \(registrations), but \(previousRegistrations.map { "\($0)" } ?? "nothing") before")
        }
        return problems
    }

    private func checkRegistered(_ expected: [String: [String]]) -> [String] {
        let uses = uses ?? []
        return expected.sorted { $0.key < $1.key }.compactMap { capability, names in
            guard uses.contains(capability) else { return nil }
            guard let ids = registeredIDs(capability) else { return "unknown capability \(capability)" }
            let expectedIDs = names.map { "\(id).\($0)" }
            return ids == expectedIDs ? nil : "\(capability) registered \(ids), expected \(expectedIDs)"
        }
    }

    private func expand(_ text: String) -> String {
        text.replacingOccurrences(of: "{id}", with: id)
    }

    private var isLoaded: Bool {
        guard let handle = dlopen(bundle.binary.path, RTLD_NOLOAD) else { return false }
        dlclose(handle)
        return true
    }

    private func counter(_ name: String) throws -> Int64 {
        try symbol("flow_test_counter", as: (@convention(c) (UnsafePointer<CChar>) -> Int64).self)(name)
    }

    private func text(_ name: String) throws -> String {
        try String(cString: symbol("flow_test_text", as: (@convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>).self)(name))
    }

    /// A function SPEC.md has the example export.
    private func symbol<Function>(_ name: String, as type: Function.Type) throws -> Function {
        // The image is never unloaded, so RTLD_NOLOAD's handle may go.
        guard let handle = dlopen(bundle.binary.path, RTLD_NOLOAD) else { throw ScenarioFailure("\(name): the module is not loaded") }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, name) else { throw ScenarioFailure("the module does not export \(name) (SDK/conformance/SPEC.md)") }
        return unsafeBitCast(symbol, to: type)
    }

    private static func color(_ values: [Float]) -> SIMD4<Float>? {
        values.count == 4 ? SIMD4(values) : nil
    }
}

// MARK: Node types

extension ScenarioSession {
    func make(_ step: ScenarioStep) async throws {
        guard let name = step.type else { throw ScenarioFailure("make needs a type") }
        guard let type = registrar?.nodeTypes.first(where: { $0.id == "\(id).\(name)" }) else {
            throw ScenarioFailure("no node type \(id).\(name) registered")
        }
        let nodes = try await Self.make(type, step.arguments?.mapValues(\.value) ?? [:])
        made = (type, nodes)
        if let expected = step.nodes?.map({ "\(id).\($0)" }), nodes.map(\.descriptor.id) != expected {
            throw ScenarioFailure("made \(nodes.map(\.descriptor.id)), expected \(expected)")
        }
    }

    /// An entry of `type` with `arguments` normalized as Flow does, made off the main actor as Flow makes it.
    private static func make(_ type: any NodeType, _ arguments: [String: PropertyValue]) async throws -> [any RenderNode] {
        let normalized = normalize(arguments, of: type)
        return try await Task.detached { try type.make(normalized) }.value
    }

    private static func normalize(_ arguments: [String: PropertyValue], of type: any NodeType) -> [String: PropertyValue] {
        Dictionary(uniqueKeysWithValues: type.parameters.map { parameter in
            (parameter.name, arguments[parameter.name].flatMap(parameter.normalize) ?? parameter.defaultValue)
        })
    }

    func update(_ step: ScenarioStep) throws {
        guard let made else { throw ScenarioFailure("update needs a make before") }
        let updated = made.type.update(made.nodes, with: Self.normalize(step.arguments?.mapValues(\.value) ?? [:], of: made.type))
        if let expected = step.result, expected.value != (updated ? 1 : 0) {
            throw ScenarioFailure("update returned \(updated), expected \(expected.value)")
        }
    }

    func filter(_ step: ScenarioStep) async throws {
        guard let made, made.type.graph == .frame else { throw ScenarioFailure("filter needs a make of a Frame Graph type before") }
        guard let input = step.input else { throw ScenarioFailure("filter needs an input") }
        let output: [Float]
        do {
            output = try await FrameSegmentRunner.run(made.nodes, input: input).values
        } catch NodePassRunner.RunnerError.noMetal4 {
            throw SkippedStep(reason: "no Metal 4 GPU")
        }
        guard let expected = step.output else { return }
        if output.count != expected.count || zip(output, expected).contains(where: { abs($0 - $1) > 2.0 / 255 }) {
            throw ScenarioFailure("output \(output), expected \(expected)")
        }
    }

    /// The registered Metal 4 nodes and samplers, then those each node type makes with its defaults.
    func allNodes() async throws -> [any ShaderNode] {
        var nodes = registrar?.renderNodes ?? []
        for type in registrar?.nodeTypes ?? [] {
            do {
                try await nodes += Self.make(type, [:])
            } catch {
                throw ScenarioFailure("\(type.id): \(error)")
            }
        }
        return nodes.compactMap { node in
            node is any Metal4ShaderNode || node is any Metal4SamplerNode ? node as? any ShaderNode : nil
        }
    }
}

/// Opens through the module's own media source, as Flow's opener would for its scheme.
private struct ModuleOpener: MediaOpener {
    let factory: any MediaSourceFactory

    func open(_ url: URL) throws -> any MediaSource {
        try factory.open(url)
    }
}

/// The module's decoder for each track, by index.
@MainActor
private struct TrackDecoders {
    var video: [Int: any VideoDecoder] = [:]
    var audio: [Int: any AudioDecoder] = [:]
    var subtitles: [Int: any SubtitleDecoder] = [:]

    init(_ tracks: [Track], registrar: RecordingComponentRegistrar, frames: CountingFrameSink, pcm: CountingPCMSink) throws {
        for track in tracks {
            switch track.format {
            case .video(let format):
                video[track.index] = try registrar.videoDecoders.first?.make(format, accepting: [.nv12], heldFrames: 4, sink: frames)
            case .audio(let format):
                guard format.sampleRate > 0, format.channelCount > 0 else { throw ScenarioFailure("track \(track.index): no sample rate or channels") }
                let output = PCMFormat(sampleRate: format.sampleRate, channelCount: format.channelCount)
                audio[track.index] = try registrar.audioDecoders.first?.make(format, output: output, sink: pcm)
                pcm.channels = format.channelCount
            case .subtitle(let format):
                subtitles[track.index] = try registrar.subtitleDecoders.first?.make(format)
            case .other:
                break
            }
        }
    }
}

/// Counts pushed frames.
private final class CountingFrameSink: FrameSink {
    private let pushed = Atomic<Int>(0)

    var count: Int { pushed.load(ordering: .relaxed) }

    func push(_ frame: VideoFrame) {
        pushed.wrappingAdd(1, ordering: .relaxed)
    }

    func framesInFlightDidDecrease() {}
}

/// Counts PCM frames written.
private final class CountingPCMSink: PCMSink {
    var channels = 1
    private(set) var frames = 0

    func write(_ samples: UnsafeBufferPointer<Float>, pts: MediaTime?) {
        frames += samples.count / max(channels, 1)
    }
}
