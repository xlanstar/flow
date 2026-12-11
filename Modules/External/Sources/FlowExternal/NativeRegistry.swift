import Darwin
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI

/// `FlowComponentRegistry` of one image: wraps each factory and node the module registers and passes it to the registry
/// of the current activation, for the capabilities both sides use.
@MainActor
final class NativeRegistry {
    /// The current activation's; `nil` outside one, so the module's calls return FLOW_ERROR_REVOKED.
    var registry: (any ComponentRegistry)?
    /// The current activation's, for `register_property`; `nil` outside one.
    var vocabulary: (any VocabularyRegistry)?
    /// Flow's and the module's in common.
    let capabilities: Set<String>
    /// Flow's.
    private let flowCapabilities: Set<String>
    /// What every component id starts with: the module's id and a dot.
    let idPrefix: String
    /// The struct the module may keep a pointer to; never freed, like the image.
    let vtable: UnsafeMutablePointer<FlowComponentRegistry>
    /// Each factory registered holds it.
    let lifetime: Unmanaged<ModuleLifetime>
    /// Releases display nodes on the main thread.
    let releases: MainThreadRelease
    /// Each registration refused once its arguments were read, as `<id>: <reason>`; for the conformance runner.
    private(set) var refusals: [String] = []

    /// - Parameters:
    ///   - capabilities: Flow's.
    ///   - uses: The module's.
    init(moduleID: String, capabilities: Set<String>, uses: Set<String>, lifetime: Unmanaged<ModuleLifetime>, releases: MainThreadRelease) {
        self.capabilities = capabilities.intersection(uses)
        flowCapabilities = capabilities
        idPrefix = moduleID + "."
        self.lifetime = lifetime
        self.releases = releases
        vtable = .allocate(capacity: 1)
        var registry = FlowComponentRegistry.empty()
        registry.register_media_source = { ctx, info, factory, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_MEDIA_SOURCE, info, factory) { _, registry, info, factory in
                try registry.register(NativeMediaSourceFactory(info: info, factory: factory))
            })
        }
        registry.register_demuxer = { ctx, info, factory, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_MEDIA_DEMUXER, info, factory) { _, registry, info, factory in
                try registry.register(NativeDemuxerFactory(info: info, factory: factory))
            })
        }
        registry.register_video_decoder = { ctx, info, factory, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_VIDEO_DECODER, info, factory) { _, registry, info, factory in
                try registry.register(NativeVideoDecoderFactory(info: info, factory: factory))
            })
        }
        registry.register_audio_decoder = { ctx, info, factory, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_AUDIO_DECODER, info, factory) { _, registry, info, factory in
                try registry.register(NativeAudioDecoderFactory(info: info, factory: factory))
            })
        }
        registry.register_subtitle_decoder = { ctx, info, factory, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_SUBTITLE_DECODER, info, factory) { _, registry, info, factory in
                try registry.register(NativeSubtitleDecoderFactory(info: info, factory: factory))
            })
        }
        registry.register_display_node = { ctx, info, node, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_DISPLAY_NODE, info, node) { this, registry, info, node in
                try registry.register(NativeDisplayNode.make(
                    id: info.id,
                    node: node,
                    metal4Refusal: this.refusal(of: FLOW_CAP_DISPLAY_NODE_METAL4),
                    usesState: this.refusal(of: FLOW_CAP_DISPLAY_NODE_STATE) == nil,
                    releases: this.releases
                ))
            })
        }
        registry.register_property = { ctx, descriptor, error in
            NativeRegistry.report(into: error, NativeRegistry.registerProperty(ctx, descriptor))
        }
        registry.register_node_type = { ctx, info, type, error in
            NativeRegistry.report(into: error, NativeRegistry.register(ctx, FLOW_CAP_NODE_TYPE, info, type) { this, registry, info, type in
                try registry.register(NativeNodeType(id: info.id, type: type, registry: this))
            })
        }
        vtable.initialize(to: registry)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    /// One `register_*`: checks the thread, the activation, the capability, and the id, then lets `register` wrap the
    /// factory and register it. The module keeps a factory whose registration failed.
    private nonisolated static func register<VTable: ModuleVTable>(
        _ ctx: UnsafeMutableRawPointer?,
        _ capability: String,
        _ info: UnsafePointer<FlowComponentInfo>?,
        _ factory: UnsafePointer<VTable>?,
        _ register: @Sendable @MainActor (NativeRegistry, any ComponentRegistry, ComponentInfo, ModuleObject<VTable>) throws -> Void
    ) -> (code: Int32, message: String?) {
        guard pthread_main_np() != 0 else { return (FLOW_ERROR_FAILED, "registry called off the main thread") }
        guard let ctx, let info, let factory else { return (FLOW_ERROR_FAILED, "NULL argument") }
        if let problem = unsetSize(factory) { return (FLOW_ERROR_FAILED, problem) }
        // Read on the main thread, checked above.
        nonisolated(unsafe) let vtable = VTable(reading: factory)
        let componentInfo: ComponentInfo
        do throws(NativeModuleError) {
            componentInfo = try ComponentInfo(FlowComponentInfo(reading: info))
        } catch {
            return (FLOW_ERROR_FAILED, error.description)
        }
        // On the main thread, checked above; the registry lives as long as the image.
        nonisolated(unsafe) let registry = ctx
        return MainActor.assumeIsolated {
            let this = Unmanaged<NativeRegistry>.fromOpaque(registry).takeUnretainedValue()
            return this.recordingRefusal(of: componentInfo.id, this.register(capability, componentInfo, vtable, register))
        }
    }

    /// `register_property`: checks the thread, then lets the activation's vocabulary register the property.
    private nonisolated static func registerProperty(_ ctx: UnsafeMutableRawPointer?, _ descriptor: FlowStr) -> (code: Int32, message: String?) {
        guard pthread_main_np() != 0 else { return (FLOW_ERROR_FAILED, "registry called off the main thread") }
        guard let ctx else { return (FLOW_ERROR_FAILED, "NULL argument") }
        let json = descriptor.string
        // On the main thread, checked above; the registry lives as long as the image.
        nonisolated(unsafe) let registry = ctx
        return MainActor.assumeIsolated {
            let this = Unmanaged<NativeRegistry>.fromOpaque(registry).takeUnretainedValue()
            let name = (try? JSONFields(json, "property").string("name")) ?? json
            return this.recordingRefusal(of: name, this.registerProperty(json))
        }
    }

    /// Returns `result`, kept in `refusals` if a failure. Not inlined into each `register` specialization, for size.
    @inline(never)
    private func recordingRefusal(of id: String, _ result: (code: Int32, message: String?)) -> (code: Int32, message: String?) {
        if result.code != FLOW_OK { refusals.append("\(id): \(result.message ?? "")") }
        return result
    }

    /// Why `vtable`'s `size` is unset: it covers only `size` and `ctx`; `nil` if set.
    nonisolated static func unsetSize<VTable: ABIStruct>(_ vtable: UnsafePointer<VTable>) -> String? {
        let size = UnsafeRawPointer(vtable).load(as: UInt32.self)
        guard size <= 2 * MemoryLayout<UnsafeRawPointer>.size else { return nil }
        return "\(VTable.typedefName).size is \(size); set it to sizeof(\(VTable.typedefName))"
    }

    /// Why `id` cannot be a component's: it must start with `prefix`, the module's id and a dot; `nil` if it can.
    nonisolated static func idProblem(_ id: String, prefix: String) -> String? {
        // One namespace across Flow and every module: e.g. `render.scale` names a node by its id.
        if id.hasPrefix(prefix), id.count > prefix.count { return nil }
        return #"component id "\#(id)" must start with "\#(prefix)" (the manifest's id and a dot)"#
    }

    /// Returns the code, with the message set in `error`.
    nonisolated static func report(into error: UnsafeMutablePointer<FlowError>?, _ result: (code: Int32, message: String?)) -> Int32 {
        if let message = result.message { withFlowStr(message) { NativeHost.set(error, $0) } }
        return result.code
    }
}

extension NativeRegistry {
    /// Wraps `vtable` only once the registry is active: an image retired and inactive may have no lifetime left.
    private func register<VTable: ModuleVTable>(
        _ capability: String,
        _ info: ComponentInfo,
        _ vtable: VTable,
        _ register: @MainActor (NativeRegistry, any ComponentRegistry, ComponentInfo, ModuleObject<VTable>) throws -> Void
    ) -> (code: Int32, message: String?) {
        guard let registry else { return (FLOW_ERROR_REVOKED, "the module is deactivated") }
        if let refusal = refusal(of: capability) { return (FLOW_ERROR_INCOMPATIBLE, refusal) }
        if let problem = Self.idProblem(info.id, prefix: idPrefix) { return (FLOW_ERROR_FAILED, problem) }
        let object = ModuleObject(vtable, lifetime: lifetime.takeUnretainedValue())
        do {
            try register(self, registry, info, object)
            return (FLOW_OK, nil)
        } catch {
            object.disown()
            return Self.failure(error)
        }
    }

    private func registerProperty(_ json: String) -> (code: Int32, message: String?) {
        guard let vocabulary else { return (FLOW_ERROR_REVOKED, "the module is deactivated") }
        if let refusal = refusal(of: FLOW_CAP_VOCABULARY_PROPERTY) { return (FLOW_ERROR_INCOMPATIBLE, refusal) }
        do {
            try vocabulary.register(PropertyDescriptor(json: json, namePrefix: idPrefix))
            return (FLOW_OK, nil)
        } catch {
            return Self.failure(error)
        }
    }

    /// The code and message of a registration that threw `error`.
    nonisolated static func failure(_ error: any Error) -> (code: Int32, message: String?) {
        if case .incompatible(let reason) = error as? NativeModuleError { return (FLOW_ERROR_INCOMPATIBLE, reason) }
        return switch error as? RegistrationError {
        case .duplicate(let id): (FLOW_ERROR_DUPLICATE, "\(id) is registered")
        case .revoked: (FLOW_ERROR_REVOKED, "the module is deactivated")
        case .unavailable(let what): (FLOW_ERROR_FAILED, "\(what) is unavailable")
        case nil: (FLOW_ERROR_FAILED, String(describing: error))
        }
    }
}

extension NativeRegistry {
    /// Why `capability` cannot be registered, naming the side that lacks it and, for the module, the fix in each SDK;
    /// `nil` if both use it.
    func refusal(of capability: String) -> String? {
        if capabilities.contains(capability) { return nil }
        guard flowCapabilities.contains(capability) else { return "Flow lacks \(capability)" }
        return "\(capability) is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)"
    }
}

/// FlowComponentInfo, copied.
struct ComponentInfo {
    var id: String
    var schemes: Set<String>

    init(_ info: FlowComponentInfo) throws(NativeModuleError) {
        id = info.id.string
        guard !id.isEmpty else { throw .invalid("a component without an id") }
        schemes = []
        if let list = info.schemes {
            for index in 0..<Int(info.scheme_count) {
                schemes.insert(list[index].string.lowercased())
            }
        }
    }
}
