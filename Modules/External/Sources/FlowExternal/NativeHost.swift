import Darwin
import FlowDiagnostics
import FlowModuleABI
import FlowModuleAPI
import Foundation
import os
import Synchronization

/// What one loaded image gets as `FlowHost`: the module's id, Flow's capabilities, its log under that id, errors,
/// references, storage, and resources. Never freed, like the image it serves.
package final class NativeHost: Sendable {
    /// `FLOW_CAP_*` Flow implements.
    package static let capabilities: Set<String> = [
        FLOW_CAP_MEDIA_SOURCE, FLOW_CAP_MEDIA_DEMUXER, FLOW_CAP_VIDEO_DECODER, FLOW_CAP_AUDIO_DECODER,
        FLOW_CAP_SUBTITLE_DECODER, FLOW_CAP_DISPLAY_NODE, FLOW_CAP_DISPLAY_NODE_METAL4, FLOW_CAP_DISPLAY_NODE_STATE,
        FLOW_CAP_DISPLAY_SAMPLER_METAL4, FLOW_CAP_VOCABULARY_PROPERTY, FLOW_CAP_NODE_TYPE, FLOW_CAP_FRAME_NODE,
        FLOW_CAP_FRAME_NODE_METAL4, FLOW_CAP_FRAME_NODE_WINDOW,
    ]

    let moduleID: String
    let capabilities: Set<String>
    let logger: Logger
    /// The struct the module keeps a pointer to.
    // Written only in init; afterwards only the module reads it.
    nonisolated(unsafe) let vtable: UnsafeMutablePointer<FlowHost>
    /// `ModuleContext.storage` of the latest activation, and its directory once the module asked.
    private let storage = Mutex<(storage: (any ModuleStorage)?, path: FlowStr)>((nil, FlowStr()))
    /// Each reference the module makes holds it; the host's own count goes when `LoadedImage` retires the image.
    let lifetime = Unmanaged.passRetained(ModuleLifetime())
    /// Where the module's nodes go once Flow lets go of them.
    let releases = MainThreadRelease()
    /// The bundle's `Contents/Resources/`; empty if it has none.
    // Written only in init; never freed.
    private nonisolated(unsafe) let resources: FlowStr

    /// - Parameter resources: The bundle's `Contents/Resources/`, if it has one.
    init(moduleID: String, capabilities: Set<String>, resources: URL?) {
        self.moduleID = moduleID
        self.capabilities = capabilities
        logger = FlowLog.logger(module: moduleID)
        self.resources = resources.map { NativeHost.persistentStr($0.path(percentEncoded: false)) } ?? FlowStr()
        vtable = .allocate(capacity: 1)
        // Never freed, like `vtable`: the module may read them at any time.
        let names = capabilities.sorted().map(NativeHost.persistentStr)
        let list = UnsafeMutablePointer<FlowStr>.allocate(capacity: max(names.count, 1))
        list.initialize(from: names, count: names.count)
        var host = FlowHost.empty()
        host.module_id = NativeHost.persistentStr(moduleID)
        host.capabilities = UnsafePointer(list)
        host.capability_count = UInt32(names.count)
        host.log = { ctx, level, message in
            NativeHost.from(ctx).logger.publish(NativeHost.logType(level), message.string)
        }
        host.error_set = { _, error, message in
            NativeHost.set(error, message)
        }
        host.error_clear = { _, error in
            guard let error, NativeHost.holdsMessage(error) else { return }
            _ = NativeHost.takeMessage(&error.pointee)
        }
        host.ref_make = { ctx, object, release in
            let lifetime = NativeHost.from(ctx).lifetime.takeUnretainedValue()
            return OpaquePointer(Unmanaged.passRetained(ModuleObjectReference(object: object, release: release, lifetime: lifetime)).toOpaque())
        }
        host.ref_retain = { _, reference in
            guard let reference else { return }
            _ = Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).retain()
        }
        host.ref_release = { _, reference in
            guard let reference else { return }
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(reference)).release()
        }
        host.storage_directory = { ctx, path, error in
            NativeHost.from(ctx).storageDirectory(path, error)
        }
        host.resources_directory = { ctx, path, error in
            let resources = NativeHost.from(ctx).resources
            guard let path, resources.data != nil else {
                withFlowStr("the bundle has no Contents/Resources") { NativeHost.set(error, $0) }
                return FLOW_ERROR_FAILED
            }
            path.pointee = resources
            return FLOW_OK
        }
        vtable.initialize(to: host)
        // Retained for good: the module may keep FlowHost even if its entry point fails.
        vtable.pointee.ctx = Unmanaged.passRetained(self).toOpaque()
    }

    /// For each activation: `storage_directory` serves this one from now on.
    func setStorage(_ storage: (any ModuleStorage)?) {
        self.storage.withLock { $0.storage = storage }
    }

    private func storageDirectory(_ path: UnsafeMutablePointer<FlowStr>?, _ error: UnsafeMutablePointer<FlowError>?) -> Int32 {
        guard let path else { return FLOW_ERROR_FAILED }
        let failure: String? = storage.withLock { state in
            if state.path.data == nil {
                guard let storage = state.storage else { return "no storage: the module is not activated, or Flow keeps none" }
                do {
                    state.path = try NativeHost.persistentStr(storage.directory().path(percentEncoded: false))
                } catch {
                    return String(describing: error)
                }
            }
            path.pointee = state.path
            return nil
        }
        guard let failure else { return FLOW_OK }
        withFlowStr(failure) { NativeHost.set(error, $0) }
        return FLOW_ERROR_FAILED
    }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> NativeHost {
        // swiftlint:disable:next force_unwrapping - Flow sets ctx; a module passes back what it was given.
        Unmanaged<NativeHost>.fromOpaque(ctx!).takeUnretainedValue()
    }

    private static func logType(_ level: Int32) -> OSLogType {
        switch level {
        case FLOW_LOG_DEBUG: .debug
        case FLOW_LOG_INFO: .info
        case FLOW_LOG_ERROR: .error
        case FLOW_LOG_FAULT: .fault
        default: .default
        }
    }

    /// A C string never freed.
    private static func persistentStr(_ text: String) -> FlowStr {
        let bytes = Array(text.utf8)
        let copy = UnsafeMutablePointer<CChar>.allocate(capacity: max(bytes.count, 1))
        for (index, byte) in bytes.enumerated() {
            copy[index] = CChar(bitPattern: byte)
        }
        return FlowStr(data: copy, length: UInt64(bytes.count))
    }

    // MARK: Errors

    /// Whether `error` is large enough to hold a message, as its writer sized it.
    private static func holdsMessage(_ error: UnsafeMutablePointer<FlowError>) -> Bool {
        // swiftlint:disable:next force_unwrapping - `message` is a stored field.
        Int(error.pointee.size) >= MemoryLayout<FlowError>.offset(of: \.message)! + MemoryLayout<FlowStr>.size
    }

    /// FlowHost.error_set: copies `message` with malloc, freeing the one set before.
    static func set(_ error: UnsafeMutablePointer<FlowError>?, _ message: FlowStr) {
        guard let error, holdsMessage(error) else { return }
        free(UnsafeMutableRawPointer(mutating: error.pointee.message.data))
        let count = Int(clamping: message.length)
        guard let copy = malloc(max(count, 1))?.assumingMemoryBound(to: CChar.self) else {
            error.pointee.message = FlowStr()
            return
        }
        if let data = message.data { copy.update(from: data, count: count) }
        error.pointee.message = FlowStr(data: copy, length: UInt64(count))
    }

    /// The message `set` wrote, freed and cleared.
    static func takeMessage(_ error: inout FlowError) -> String {
        let message = error.message.string
        free(UnsafeMutableRawPointer(mutating: error.message.data))
        error.message = FlowStr()
        return message
    }
}

/// A FlowRef from `ref_make`: releases the module's object when the last reference goes. Other FlowRefs are any Swift
/// object Flow owns, such as `Packet.owner`, so passing those to a module allocates nothing.
// @unchecked Sendable: the fields are immutable, and `release` may run on any thread by the ABI.
final class ModuleObjectReference: @unchecked Sendable {
    private let object: UnsafeMutableRawPointer?
    private let release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    /// Holds `FlowModule.destroy` off until after `release`.
    private let lifetime: ModuleLifetime

    init(object: UnsafeMutableRawPointer?, release: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, lifetime: ModuleLifetime) {
        self.object = object
        self.release = release
        self.lifetime = lifetime
    }

    deinit {
        release?(object)
    }
}
