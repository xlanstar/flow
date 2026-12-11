import Darwin
import FlowModuleABI
public import FlowModuleSDK
public import Foundation
import Synchronization

/// A module's entry point, `flow_module_v0`, as a C function: what `TestHost(moduleID:entry:)` calls for a module not
/// written with FlowModuleSDK.
public typealias ModuleEntryPoint = @convention(c) (UnsafeRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32

/// A fake Flow for one module: calls its entry point, activates it, and drives the components it registers through
/// flow_module.h as Flow does, so a module can be tested without Flow. Registration follows Flow's rules: main thread,
/// only while active, only capabilities both sides list, only ids that start with the module's id and a dot.
///
/// ```swift
/// let host = try TestHost(HelloModule.self)
/// try host.activate()
/// let source = try host.open(#require(URL(string: "hello://world")))
/// ```
@MainActor
public final class TestHost {
    /// What `FlowHost.log` received.
    public struct LogEntry: Sendable, Hashable {
        public var level: LogLevel
        public var message: String

        public init(_ level: LogLevel, _ message: String) {
            self.level = level
            self.message = message
        }
    }

    /// `FlowHost.module_id`: the manifest's id.
    public let moduleID: String
    /// The capabilities the module lists in `FlowModule.uses`.
    public let uses: Set<Capability>
    public private(set) var isActive = false
    /// Components of the current activation, in registration order.
    public private(set) var mediaSources: [TestMediaSourceFactory] = []
    public private(set) var demuxers: [TestDemuxerFactory] = []
    public private(set) var videoDecoders: [TestVideoDecoderFactory] = []
    public private(set) var audioDecoders: [TestAudioDecoderFactory] = []
    public private(set) var subtitleDecoders: [TestSubtitleDecoderFactory] = []
    public private(set) var displayNodes: [TestDisplayNode] = []
    public private(set) var nodeTypes: [TestNodeType] = []
    /// Properties of the current activation, in registration order, as Flow read them.
    public private(set) var properties: [PropertyDescriptor] = []

    let state: HostState
    /// What `FlowHost.capabilities` lists.
    private let capabilities: Set<Capability>
    private let module: FlowModuleABI.FlowModule
    private let registry: RegistryState

    /// Loads `type`, a FlowModuleSDK module, through its entry point. `moduleID` is by default the `id` of the first
    /// `flowmodule.json` in the directories above `filePath`, the calling test's file, so the tests check the manifest
    /// against the module's component ids. `capabilities` are Flow's; `storage` is what `FlowHost.storage_directory`
    /// makes and returns from the first activation on, `resources` what `FlowHost.resources_directory` returns, as the
    /// bundle's `Contents/Resources/` (none if `nil`): `FlowMetalLibrary`'s metallib is in the module target's
    /// `Bundle.module.resourceURL`.
    public convenience init<Module: FlowModuleSDK.FlowModule>(
        _ type: Module.Type,
        moduleID: String? = nil,
        capabilities: Set<Capability> = Capability.all,
        storage: URL? = nil,
        resources: URL? = nil,
        filePath: StaticString = #filePath
    ) throws(ModuleError) {
        let id = if let moduleID { moduleID } else { try Self.manifestModuleID(above: URL(filePath: "\(filePath)")) }
        try self.init(
            moduleID: id,
            capabilities: capabilities,
            storage: storage,
            resources: resources
        ) { FlowModuleSDK.entry(Module.self, host: $0, module: $1, error: $2) }
    }

    /// Loads a module through `entry`; by default the `flow_module_v0` the test process exports, as a C or C++ target's
    /// tests do. `moduleID` and the rest as in `init(_:moduleID:capabilities:storage:resources:filePath:)`.
    public convenience init(
        moduleID: String? = nil,
        entry: ModuleEntryPoint? = nil,
        capabilities: Set<Capability> = Capability.all,
        storage: URL? = nil,
        resources: URL? = nil,
        filePath: StaticString = #filePath
    ) throws(ModuleError) {
        // RTLD_DEFAULT, which Swift does not import.
        let exported = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "flow_module_v0")
        guard let entry = entry ?? exported.map({ unsafeBitCast($0, to: ModuleEntryPoint.self) }) else {
            throw ModuleError(.failed, "the test process exports no flow_module_v0; pass entry")
        }
        let id = if let moduleID { moduleID } else { try Self.manifestModuleID(above: URL(filePath: "\(filePath)")) }
        try self.init(
            moduleID: id,
            capabilities: capabilities,
            storage: storage,
            resources: resources
        ) { entry($0, $1, $2) }
    }

    private init(
        moduleID: String,
        capabilities: Set<Capability>,
        storage: URL?,
        resources: URL?,
        entry: (UnsafeRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32
    ) throws(ModuleError) {
        let state = HostState(moduleID: moduleID, capabilities: capabilities, storage: storage, resources: resources)
        var module = FlowModuleABI.FlowModule.empty()
        var error = FlowError.empty()
        let code = withUnsafeMutablePointer(to: &module) { module in
            withUnsafeMutablePointer(to: &error) { entry(state.vtable, module, $0) }
        }
        let message = HostState.takeMessage(&error)
        guard code == FLOW_OK else { throw ModuleError(ModuleError.Code(rawValue: code), message) }
        guard module.activate != nil else { throw ModuleError(.failed, "FlowModule.activate is missing") }
        var uses: Set<Capability> = []
        if let list = module.uses {
            for index in 0..<Int(module.use_count) {
                uses.insert(Capability(rawValue: list[index].string))
            }
        }
        self.moduleID = moduleID
        self.uses = uses
        self.capabilities = capabilities
        self.module = module
        self.state = state
        state.lifetime.takeUnretainedValue().module = module
        registry = RegistryState(capabilities: Set(capabilities.intersection(uses).map(\.rawValue)))
        registry.host = self
    }

    /// The `id` of the first `flowmodule.json` in the directories above `file`.
    package static func manifestModuleID(above file: URL) throws(ModuleError) -> String {
        var directory = file.deletingLastPathComponent().standardizedFileURL
        while true {
            let manifest = directory.appending(path: "flowmodule.json")
            if let data = try? Data(contentsOf: manifest) {
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let id = json["id"] as? String else {
                    throw ModuleError(.failed, "\(manifest.path(percentEncoded: false)) has no id")
                }
                return id
            }
            guard directory.pathComponents.count > 1 else {
                throw ModuleError(.failed, "no flowmodule.json above \(file.path(percentEncoded: false)); pass moduleID")
            }
            directory.deleteLastPathComponent()
        }
    }

    // MARK: Components by name

    /// The registered component of id `componentID(name)`, e.g. `mediaSource("source")` for `com.example.hello.source`.
    public func mediaSource(_ name: String) -> TestMediaSourceFactory? { mediaSources.first { $0.id == componentID(name) } }
    public func demuxer(_ name: String) -> TestDemuxerFactory? { demuxers.first { $0.id == componentID(name) } }
    public func videoDecoder(_ name: String) -> TestVideoDecoderFactory? { videoDecoders.first { $0.id == componentID(name) } }
    public func audioDecoder(_ name: String) -> TestAudioDecoderFactory? { audioDecoders.first { $0.id == componentID(name) } }
    public func subtitleDecoder(_ name: String) -> TestSubtitleDecoderFactory? { subtitleDecoders.first { $0.id == componentID(name) } }
    public func displayNode(_ name: String) -> TestDisplayNode? { displayNodes.first { $0.id == componentID(name) } }
    public func nodeType(_ name: String) -> TestNodeType? { nodeTypes.first { $0.id == componentID(name) } }
    public func property(_ name: String) -> PropertyDescriptor? { properties.first { $0.name == componentID(name) } }

    private func componentID(_ name: String) -> String { "\(moduleID).\(name)" }

    /// Opens `url` as Flow does: with each media source of its scheme in turn, until one opens it.
    public func open(_ url: URL) throws(ModuleError) -> TestMediaSource {
        let scheme = url.scheme?.lowercased() ?? ""
        var failure = ModuleError(.failed, "no media source for \(scheme):")
        for factory in mediaSources where factory.schemes.contains(scheme) {
            do {
                return try factory.open(url)
            } catch {
                failure = error
            }
        }
        throw failure
    }

    /// What the module logged, oldest first.
    public var logs: [LogEntry] { state.logs.withLock { $0 } }

    /// References from `FlowHost.ref_make` not released yet.
    public var liveReferences: Int { state.references.load(ordering: .relaxed) }

    /// `FlowModule.destroy` ran: after `retire()`, once every component, object, and reference made from the module was
    /// released.
    public var isDestroyed: Bool { state.destroyed.value.load(ordering: .relaxed) }

    /// `FlowModule.activate`: the module registers its components.
    public func activate() throws(ModuleError) {
        guard !state.isRetired.load(ordering: .relaxed) else { throw ModuleError(.failed, "the module is retired") }
        guard !isActive else { return }
        isActive = true
        var error = FlowError.empty()
        let code = module.activate?(module.ctx, registry.vtable, &error) ?? FLOW_ERROR_FAILED
        let message = HostState.takeMessage(&error)
        guard code == FLOW_OK else {
            revoke()
            throw ModuleError(ModuleError.Code(rawValue: code), message)
        }
    }

    /// `FlowModule.deactivate`; registrations are revoked and the components released.
    public func deactivate() {
        guard isActive else { return }
        module.deactivate?(module.ctx)
        revoke()
    }

    /// As when the module is uninstalled: deactivates it, and lets `FlowModule.destroy` run once everything made from it
    /// is released.
    public func retire() {
        deactivate()
        guard !state.isRetired.exchange(true, ordering: .relaxed) else { return }
        state.lifetime.release()
    }

    private func revoke() {
        isActive = false
        mediaSources = []
        demuxers = []
        videoDecoders = []
        audioDecoders = []
        subtitleDecoders = []
        displayNodes = []
        nodeTypes = []
        properties = []
    }

    /// Registers a component the module passed, as Flow's registry does.
    fileprivate func register(_ capability: Capability, _ id: String, _ add: (ModuleLifetime) throws(ModuleError) -> Void) throws(ModuleError) {
        guard isActive else { throw ModuleError(.revoked, "the module is deactivated") }
        if let refusal = refusal(of: capability) { throw refusal }
        guard !id.isEmpty else { throw ModuleError(.failed, "a component without an id") }
        let prefix = moduleID + "."
        guard id.hasPrefix(prefix), id.count > prefix.count else {
            throw ModuleError(.failed, "component id \"\(id)\" must start with \"\(prefix)\" (the manifest's id and a dot)")
        }
        try add(state.lifetime.takeUnretainedValue())
    }

    /// Why `capability` cannot be registered, as Flow words it; `nil` if Flow and the module both list it.
    func refusal(of capability: Capability) -> ModuleError? {
        guard !registry.capabilities.contains(capability.rawValue) else { return nil }
        return ModuleError(.incompatible, capabilities.contains(capability)
            ? "\(capability.rawValue) is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)"
            : "Flow lacks \(capability.rawValue)")
    }

    fileprivate func add(_ factory: TestMediaSourceFactory) { mediaSources.append(factory) }
    fileprivate func add(_ factory: TestDemuxerFactory) { demuxers.append(factory) }
    fileprivate func add(_ factory: TestVideoDecoderFactory) { videoDecoders.append(factory) }
    fileprivate func add(_ factory: TestAudioDecoderFactory) { audioDecoders.append(factory) }
    fileprivate func add(_ factory: TestSubtitleDecoderFactory) { subtitleDecoders.append(factory) }
    fileprivate func add(_ node: TestDisplayNode) { displayNodes.append(node) }

    fileprivate func add(_ type: TestNodeType) { nodeTypes.append(type) }

    /// Registers a property the module passed, as Flow's registry does.
    fileprivate func registerProperty(_ json: String) throws(ModuleError) {
        guard isActive else { throw ModuleError(.revoked, "the module is deactivated") }
        if let refusal = refusal(of: .vocabularyProperty) { throw refusal }
        let property = try PropertyDescriptor(json: json, namePrefix: moduleID + ".")
        guard !properties.contains(where: { $0.name == property.name }) else {
            throw ModuleError(.duplicate, "\(property.name) is registered")
        }
        properties.append(property)
    }
}

/// What `FlowHost.ctx` points to. Never freed, like Flow's: the module may call its host at any time.
final class HostState: Sendable {
    // Written only in init; afterwards only the module reads it.
    nonisolated(unsafe) let vtable: UnsafeMutablePointer<FlowHost>
    /// For the SDK's bridges of what this host passes the module, such as a demuxer's source.
    let host: ModuleHost
    let logs = Mutex<[TestHost.LogEntry]>([])
    let references = Atomic<Int>(0)
    let destroyed = Flag()
    let isRetired = Atomic<Bool>(false)
    /// Each reference and component holds it; the host's own count goes at `retire()`.
    let lifetime: Unmanaged<ModuleLifetime>
    private let storage: URL?
    private let storagePath = Mutex<UInt>(0)
    private let arena = ABIArena()
    /// `resources`' path, never freed; empty for none. Immutable, so read on any thread.
    private nonisolated(unsafe) let resources: FlowStr

    init(moduleID: String, capabilities: Set<Capability>, storage: URL?, resources: URL?) {
        self.storage = storage
        self.resources = arena.str(resources?.path(percentEncoded: false))
        let destroyed = destroyed
        lifetime = Unmanaged.passRetained(ModuleLifetime { destroyed.value.store(true, ordering: .relaxed) })
        let names = capabilities.map(\.rawValue).sorted().map(arena.str)
        vtable = .allocate(capacity: 1)
        var flow = FlowHost.empty()
        flow.module_id = arena.str(moduleID)
        flow.capabilities = arena.copy(names)
        flow.capability_count = UInt32(names.count)
        flow.log = { ctx, level, message in
            let entry = TestHost.LogEntry(LogLevel(rawValue: level), message.string)
            HostState.from(ctx).logs.withLock { $0.append(entry) }
        }
        flow.error_set = { _, error, message in HostState.set(error, message.string) }
        flow.error_clear = { _, error in
            guard let error else { return }
            _ = HostState.takeMessage(&error.pointee)
        }
        flow.ref_make = { ctx, object, release in
            let state = HostState.from(ctx)
            let reference = ModuleReference(object: object, release: release, state: state)
            return OpaquePointer(Unmanaged.passRetained(reference).toOpaque())
        }
        flow.ref_retain = { _, reference in
            guard let reference else { return }
            _ = Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).retain()
        }
        flow.ref_release = { _, reference in
            guard let reference else { return }
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).release()
        }
        flow.storage_directory = { ctx, path, error in
            HostState.from(ctx).storageDirectory(path, error)
        }
        flow.resources_directory = { ctx, path, error in
            let resources = HostState.from(ctx).resources
            guard let path, resources.data != nil else {
                HostState.set(error, "the bundle has no Contents/Resources")
                return FLOW_ERROR_FAILED
            }
            path.pointee = resources
            return FLOW_OK
        }
        vtable.initialize(to: flow)
        host = ModuleHost(borrowing: vtable)
        vtable.pointee.ctx = Unmanaged.passRetained(self).toOpaque()
    }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> HostState {
        // swiftlint:disable:next force_unwrapping - This host sets ctx; the module passes back what it was given.
        Unmanaged<HostState>.fromOpaque(ctx!).takeUnretainedValue()
    }

    private func storageDirectory(_ path: UnsafeMutablePointer<FlowStr>?, _ failure: UnsafeMutablePointer<FlowError>?) -> Int32 {
        guard let path, let storage else {
            HostState.set(failure, "no storage")
            return FLOW_ERROR_FAILED
        }
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        } catch {
            HostState.set(failure, String(describing: error))
            return FLOW_ERROR_FAILED
        }
        let copy = storagePath.withLock { address in
            if address == 0 {
                let text = arena.str(storage.path(percentEncoded: false))
                address = UInt(bitPattern: arena.copy(text))
            }
            return address
        }
        // swiftlint:disable:next force_unwrapping - Set above, never freed.
        path.pointee = UnsafePointer<FlowStr>(bitPattern: copy)!.pointee
        return FLOW_OK
    }

    // MARK: Errors

    /// FlowHost.error_set: copies `message` with malloc, freeing the one set before.
    static func set(_ error: UnsafeMutablePointer<FlowError>?, _ message: String) {
        guard let error, Int(error.pointee.size) >= MemoryLayout<FlowError>.size else { return }
        free(UnsafeMutableRawPointer(mutating: error.pointee.message.data))
        let bytes = Array(message.utf8)
        guard let copy = malloc(max(bytes.count, 1))?.assumingMemoryBound(to: CChar.self) else {
            error.pointee.message = FlowStr()
            return
        }
        for (index, byte) in bytes.enumerated() {
            copy[index] = CChar(bitPattern: byte)
        }
        error.pointee.message = FlowStr(data: copy, length: UInt64(bytes.count))
    }

    /// The message `set` wrote, freed and cleared.
    static func takeMessage(_ error: inout FlowError) -> String {
        let message = error.message.string
        free(UnsafeMutableRawPointer(mutating: error.message.data))
        error.message = FlowStr()
        return message
    }
}

final class Flag: Sendable {
    let value = Atomic<Bool>(false)
}

/// A FlowRef from `ref_make`: releases the module's object when the last count goes.
// @unchecked Sendable: immutable, and the ABI lets `release` run on any thread.
final class ModuleReference: @unchecked Sendable {
    private let object: UnsafeMutableRawPointer?
    private let release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    private let state: HostState
    /// Holds `FlowModule.destroy` off until after `release`.
    private let lifetime: ModuleLifetime

    init(object: UnsafeMutableRawPointer?, release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, state: HostState) {
        self.object = object
        self.release = release
        self.state = state
        lifetime = state.lifetime.takeUnretainedValue()
        state.references.wrappingAdd(1, ordering: .relaxed)
    }

    deinit {
        release?(object)
        state.references.wrappingSubtract(1, ordering: .relaxed)
    }
}

/// Calls `FlowModule.destroy` once the module is retired and every component, object, and reference made from it is
/// gone, as each holds this.
// @unchecked Sendable: `module` is written once, on the main thread, before anything else holds this.
final class ModuleLifetime: @unchecked Sendable {
    var module: FlowModuleABI.FlowModule?
    private let destroyed: @Sendable () -> Void

    init(destroyed: @escaping @Sendable () -> Void) {
        self.destroyed = destroyed
    }

    deinit {
        guard let module else { return }
        module.destroy?(module.ctx)
        destroyed()
    }
}

/// The FlowComponentRegistry the module registers through. Never freed: the module may keep it.
@MainActor
final class RegistryState {
    let capabilities: Set<String>
    weak var host: TestHost?
    let vtable: UnsafeMutablePointer<FlowComponentRegistry>

    init(capabilities: Set<String>) {
        self.capabilities = capabilities
        vtable = .allocate(capacity: 1)
        var flow = FlowComponentRegistry.empty()
        flow.register_media_source = { ctx, info, factory, error in
            RegistryState.register(ctx, .mediaSource, info, factory, error) { host, id, schemes, factory, lifetime throws(ModuleError) in
                try host.add(TestMediaSourceFactory(id: id, schemes: schemes, vtable: factory, host: host.state, lifetime: lifetime))
            }
        }
        flow.register_demuxer = { ctx, info, factory, error in
            RegistryState.register(ctx, .mediaDemuxer, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestDemuxerFactory(id: id, vtable: factory, host: host, lifetime: lifetime))
            }
        }
        flow.register_video_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .videoDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestVideoDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        flow.register_audio_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .audioDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestAudioDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        flow.register_subtitle_decoder = { ctx, info, factory, error in
            RegistryState.register(ctx, .subtitleDecoder, info, factory, error) { host, id, _, factory, lifetime throws(ModuleError) in
                try host.add(TestSubtitleDecoderFactory(id: id, vtable: factory, lifetime: lifetime))
            }
        }
        flow.register_display_node = { ctx, info, node, error in
            RegistryState.register(ctx, .displayNode, info, node, error) { host, id, _, node, lifetime throws(ModuleError) in
                try host.add(TestDisplayNode(
                    id: id,
                    vtable: node,
                    metal4Refusal: host.refusal(of: .displayNodeMetal4),
                    samplerRefusal: host.refusal(of: .displaySamplerMetal4),
                    usesState: host.refusal(of: .displayNodeState) == nil,
                    lifetime: lifetime
                ))
            }
        }
        flow.register_node_type = { ctx, info, type, error in
            RegistryState.register(ctx, .nodeType, info, type, error) { host, id, _, type, lifetime throws(ModuleError) in
                // Before the type holds the vtable: on an error the module keeps it.
                guard !host.nodeTypes.contains(where: { $0.id == id }) else { throw ModuleError(.duplicate, "\(id) is registered") }
                try host.add(TestNodeType(
                    id: id,
                    vtable: type,
                    idPrefix: host.moduleID + ".",
                    displayRefusal: host.refusal(of: .displayNode),
                    metal4Refusal: host.refusal(of: .displayNodeMetal4),
                    samplerRefusal: host.refusal(of: .displaySamplerMetal4),
                    usesState: host.refusal(of: .displayNodeState) == nil,
                    lifetime: lifetime
                ))
            }
        }
        flow.register_property = { ctx, descriptor, failure in
            RegistryState.registerProperty(ctx, descriptor, failure)
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passRetained(self).toOpaque()
    }

    /// `register_property`, on the main thread; reports a failure in `failure`.
    private nonisolated static func registerProperty(
        _ ctx: UnsafeMutableRawPointer?,
        _ descriptor: FlowStr,
        _ failure: UnsafeMutablePointer<FlowError>?
    ) -> Int32 {
        guard pthread_main_np() != 0 else {
            HostState.set(failure, "registry called off the main thread")
            return FLOW_ERROR_FAILED
        }
        let json = descriptor.string
        nonisolated(unsafe) let failure = failure
        let address = UInt(bitPattern: ctx)
        return MainActor.assumeIsolated {
            // swiftlint:disable:next force_unwrapping - The address of this registry.
            let state = Unmanaged<RegistryState>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
            guard let host = state.host else { return FLOW_ERROR_REVOKED }
            do throws(ModuleError) {
                try host.registerProperty(json)
                return FLOW_OK
            } catch {
                HostState.set(failure, error.message)
                return error.code.rawValue
            }
        }
    }

    /// One `register_*`: on the main thread, copies `info` and `factory` and lets `add` wrap it; reports a failure in
    /// `error`, in which case the module keeps the factory.
    // swiftlint:disable:next function_parameter_count - The C function's four, then what each kind differs in.
    private nonisolated static func register<VTable: ABIStruct>(
        _ ctx: UnsafeMutableRawPointer?,
        _ capability: Capability,
        _ info: UnsafePointer<FlowComponentInfo>?,
        _ factory: UnsafePointer<VTable>?,
        _ failure: UnsafeMutablePointer<FlowError>?,
        _ add: @MainActor (TestHost, String, Set<String>, VTable, ModuleLifetime) throws(ModuleError) -> Void
    ) -> Int32 {
        guard pthread_main_np() != 0 else {
            HostState.set(failure, "registry called off the main thread")
            return FLOW_ERROR_FAILED
        }
        guard let ctx, let info, let factory else {
            HostState.set(failure, "no info or factory")
            return FLOW_ERROR_FAILED
        }
        // Covering only `size` and `ctx`: the module left `size` unset.
        let size = UnsafeRawPointer(factory).load(as: UInt32.self)
        guard size > 2 * MemoryLayout<UnsafeRawPointer>.size else {
            HostState.set(failure, "\(VTable.typedefName).size is \(size); set it to sizeof(\(VTable.typedefName))")
            return FLOW_ERROR_FAILED
        }
        let componentInfo = FlowComponentInfo(reading: info)
        // The module's, used on the main thread it registered on.
        nonisolated(unsafe) let vtable = VTable(reading: factory)
        nonisolated(unsafe) let failure = failure
        let id = componentInfo.id.string
        var schemes: Set<String> = []
        if let list = componentInfo.schemes {
            for index in 0..<Int(componentInfo.scheme_count) {
                schemes.insert(list[index].string.lowercased())
            }
        }
        let address = UInt(bitPattern: ctx)
        return MainActor.assumeIsolated {
            // swiftlint:disable:next force_unwrapping - The address of this registry.
            let state = Unmanaged<RegistryState>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
            guard let host = state.host else { return FLOW_ERROR_REVOKED }
            do throws(ModuleError) {
                try host.register(capability, id) { lifetime throws(ModuleError) in try add(host, id, schemes, vtable, lifetime) }
                return FLOW_OK
            } catch {
                HostState.set(failure, error.message)
                return error.code.rawValue
            }
        }
    }
}
