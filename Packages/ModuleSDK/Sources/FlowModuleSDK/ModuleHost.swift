package import FlowModuleABI
public import Foundation
public import Metal

/// A feature of the ABI (`FLOW_CAP_*`, `<domain>.<component>[.<feature>]`). Flow and the module each list theirs; only
/// those both list work. Capabilities starting with `x-` carry no stability promise.
public struct Capability: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        rawValue = value
    }

    public static let mediaSource = Capability(rawValue: FLOW_CAP_MEDIA_SOURCE)
    public static let mediaDemuxer = Capability(rawValue: FLOW_CAP_MEDIA_DEMUXER)
    public static let videoDecoder = Capability(rawValue: FLOW_CAP_VIDEO_DECODER)
    public static let audioDecoder = Capability(rawValue: FLOW_CAP_AUDIO_DECODER)
    public static let subtitleDecoder = Capability(rawValue: FLOW_CAP_SUBTITLE_DECODER)
    /// Display Graph nodes; each runtime's nodes need its capability too, such as `.displayNodeMetal4`.
    public static let displayNode = Capability(rawValue: FLOW_CAP_DISPLAY_NODE)
    public static let displayNodeMetal4 = Capability(rawValue: FLOW_CAP_DISPLAY_NODE_METAL4)
    /// A node's state for each plan: `NodeTextures.state`, read in `Metal4NodePass.state`.
    public static let displayNodeState = Capability(rawValue: FLOW_CAP_DISPLAY_NODE_STATE)
    /// Samplers Flow's Metal 4 runtime links into a pass of its own: `Metal4SamplerNode`.
    public static let displaySamplerMetal4 = Capability(rawValue: FLOW_CAP_DISPLAY_SAMPLER_METAL4)
    /// Properties of the module's own: `ComponentRegistry.register(_: PropertyDescriptor)`.
    public static let vocabularyProperty = Capability(rawValue: FLOW_CAP_VOCABULARY_PROPERTY)
    /// Kinds of nodes users add to a list, each entry with its own arguments: `ComponentRegistry.register(_: some
    /// NodeType)`.
    public static let nodeType = Capability(rawValue: FLOW_CAP_NODE_TYPE)
    /// Node types of the Frame Graph (`NodeGraph.frame`) and their `FilterNode`s; each runtime's nodes need its
    /// capability too, such as `.frameNodeMetal4`.
    public static let frameNode = Capability(rawValue: FLOW_CAP_FRAME_NODE)
    public static let frameNodeMetal4 = Capability(rawValue: FLOW_CAP_FRAME_NODE_METAL4)
    /// `Metal4FilterNode`s that read neighboring frames or raise the frame rate: `window`, `passesInputFrames`, and
    /// `Metal4FramePass.frame(_:)` and `position`.
    public static let frameNodeWindow = Capability(rawValue: FLOW_CAP_FRAME_NODE_WINDOW)

    /// Every capability of this SDK's ABI.
    public static let all: Set<Capability> = [
        .mediaSource, .mediaDemuxer, .videoDecoder, .audioDecoder, .subtitleDecoder, .displayNode, .displayNodeMetal4,
        .displayNodeState, .displaySamplerMetal4, .vocabularyProperty, .nodeType, .frameNode, .frameNodeMetal4,
        .frameNodeWindow,
    ]
}

public enum LogLevel: Sendable, Hashable {
    case debug
    case info
    case `default`
    case error
    case fault

    package var rawValue: Int32 {
        switch self {
        case .debug: FLOW_LOG_DEBUG
        case .info: FLOW_LOG_INFO
        case .default: FLOW_LOG_DEFAULT
        case .error: FLOW_LOG_ERROR
        case .fault: FLOW_LOG_FAULT
        }
    }

    package init(rawValue: Int32) {
        self = switch rawValue {
        case FLOW_LOG_DEBUG: .debug
        case FLOW_LOG_INFO: .info
        case FLOW_LOG_ERROR: .error
        case FLOW_LOG_FAULT: .fault
        default: .default
        }
    }
}

/// What Flow gives the module (`FlowHost`): its id, Flow's capabilities, its log, references it counts, and storage.
/// Valid for the life of the process; every method may be called on any thread.
public struct ModuleHost: @unchecked Sendable {
    /// The SDK's copy of Flow's struct, zero past the size Flow wrote; never freed, like Flow's.
    // @unchecked Sendable: the copy is immutable, and Flow's functions may be called on any thread.
    package let vtable: UnsafePointer<FlowHost>

    /// Copies `host` as far as its writer sized it.
    package init(copying host: UnsafePointer<FlowHost>) {
        let copy = UnsafeMutablePointer<FlowHost>.allocate(capacity: 1)
        copy.initialize(to: FlowHost(reading: host))
        vtable = UnsafePointer(copy)
    }

    /// `host` itself, for a host built against this header that never frees it.
    package init(borrowing host: UnsafePointer<FlowHost>) {
        vtable = host
    }

    /// The manifest's id. Every component id starts with it and a dot, e.g. `com.example.av1.decoder` for
    /// `com.example.av1`; registering any other fails.
    public var moduleID: String { vtable.pointee.module_id.string }

    /// The id of the module's component `name`: `moduleID`, a dot, and `name`.
    public func componentID(_ name: String) -> String {
        "\(moduleID).\(name)"
    }

    /// The capabilities Flow implements.
    public var capabilities: Set<Capability> {
        guard let list = vtable.pointee.capabilities else { return [] }
        return Set((0..<Int(vtable.pointee.capability_count)).map { Capability(rawValue: list[$0].string) })
    }

    /// Writes `message` to Flow's log, under the module's id.
    public func log(_ level: LogLevel, _ message: String) {
        guard let log = vtable.pointee.log else { return }
        withFlowStr(message) { log(vtable.pointee.ctx, level.rawValue, $0) }
    }

    /// A reference Flow counts, of count 1, that keeps `object` until the count drops to 0; e.g. a packet's owner.
    /// Make one only during a call from Flow or while an object Flow holds is alive.
    public func makeReference(to object: some AnyObject & Sendable) -> HostReference {
        let retained = Unmanaged.passRetained(object as AnyObject).toOpaque()
        // swiftlint:disable:next force_unwrapping - Every ABI 0 host has ref_make.
        let pointer = vtable.pointee.ref_make!(vtable.pointee.ctx, retained) { object in
            guard let object else { return }
            Unmanaged<AnyObject>.fromOpaque(object).release()
        }
        // swiftlint:disable:next force_unwrapping - ref_make returns a reference.
        return HostReference(host: self, pointer: pointer!)
    }

    /// The module's own directory, made on the first call, from the first activation on. Fails where Flow keeps no files
    /// for modules.
    public func storageDirectory() throws(ModuleError) -> URL {
        guard let directory = vtable.pointee.storage_directory else { throw ModuleError(.incompatible, "Flow has no storage") }
        var path = FlowStr()
        try check { directory(vtable.pointee.ctx, &path, $0) }
        return URL(filePath: path.string, directoryHint: .isDirectory)
    }

    /// The bundle's `Contents/Resources/`, e.g. for a metallib; fails if the bundle has none. Not `Bundle.module`, which
    /// Flow cannot resolve.
    public func resourcesDirectory() throws(ModuleError) -> URL {
        guard let directory = vtable.pointee.resources_directory else { throw ModuleError(.incompatible, "Flow has no resources") }
        var path = FlowStr()
        try check { directory(vtable.pointee.ctx, &path, $0) }
        return URL(filePath: path.string, directoryHint: .isDirectory)
    }

    /// The Metal library `<name>.metallib` in `resourcesDirectory()`, for `device`; without `name`, the only `.metallib`
    /// there, such as the one `FlowMetalLibrary` compiles.
    public func makeShaderLibrary(device: any MTLDevice, named name: String? = nil) throws(ModuleError) -> any MTLLibrary {
        let directory = try resourcesDirectory()
        let path = directory.path(percentEncoded: false)
        let libraries = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { $0.hasSuffix(".metallib") }.sorted()
        let has = libraries.joined(separator: ", ")
        let file: String
        if let name {
            file = "\(name).metallib"
            guard libraries.contains(file) else { throw ModuleError(.failed, "no \(file) in \(path)" + (has.isEmpty ? "" : " (has \(has))")) }
        } else {
            guard libraries.count == 1 else {
                throw ModuleError(.failed, libraries.isEmpty ? "no .metallib in \(path)" : "\(path) has \(has); pass a name")
            }
            file = libraries[0]
        }
        let url = directory.appending(path: file)
        do {
            return try device.makeLibrary(URL: url)
        } catch {
            throw ModuleError(.failed, "\(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }

    // MARK: Errors

    /// FlowHost.error_set.
    package func setError(_ error: UnsafeMutablePointer<FlowError>?, _ message: String) {
        guard let error, let set = vtable.pointee.error_set else { return }
        withFlowStr(message) { set(vtable.pointee.ctx, error, $0) }
    }

    /// The message Flow set in an error the module passed, freed with FlowHost.error_clear.
    package func takeMessage(_ error: inout FlowError) -> String {
        guard error.message.data != nil else { return "" }
        let message = error.message.string
        vtable.pointee.error_clear?(vtable.pointee.ctx, &error)
        return message
    }
}

/// A reference Flow counts (`FlowRef`), such as a packet's owner: `retain` and `release` it as in C. Holding the value
/// holds no count.
public struct HostReference: @unchecked Sendable, Hashable {
    // @unchecked Sendable: Flow counts references on any thread.
    package let host: ModuleHost
    package let pointer: OpaquePointer

    package init(host: ModuleHost, pointer: OpaquePointer) {
        self.host = host
        self.pointer = pointer
    }

    public func retain() {
        host.vtable.pointee.ref_retain?(host.vtable.pointee.ctx, pointer)
    }

    public func release() {
        host.vtable.pointee.ref_release?(host.vtable.pointee.ctx, pointer)
    }

    public static func == (lhs: HostReference, rhs: HostReference) -> Bool { lhs.pointer == rhs.pointer }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pointer)
    }
}
