import FlowModuleABI
import FlowModuleAPI
import Foundation

/// The module's FlowMediaSourceFactory as a MediaSourceFactory.
struct NativeMediaSourceFactory: MediaSourceFactory {
    let id: String
    let schemes: Set<String>
    let factory: ModuleObject<FlowMediaSourceFactory>

    init(info: ComponentInfo, factory: ModuleObject<FlowMediaSourceFactory>) throws(NativeModuleError) {
        guard factory.vtable.open != nil else { throw .missingFunction("FlowMediaSourceFactory.open") }
        id = info.id
        schemes = info.schemes
        self.factory = factory
    }

    func open(_ url: URL) throws -> any MediaSource {
        let vtable = factory.vtable
        var source = FlowMediaSource.empty()
        let (code, message) = withFlowStr(url.absoluteString) { text in
            withModuleError { vtable.open?(vtable.ctx, text, &source, $0) ?? FLOW_ERROR_FAILED }
        }
        guard code == FLOW_OK else { throw NativeModuleError.failed(code: code, message: message) }
        return try NativeMediaSource(source, opened: url, factory: factory)
    }
}

/// The module's FlowMediaSource as a MediaSource.
// @unchecked Sendable: `vtable` is immutable; `read` runs on the Demux thread and `cancel` on any, as the ABI says.
final class NativeMediaSource: MediaSource, @unchecked Sendable {
    let url: URL
    private let vtable: FlowMediaSource
    private let factory: ModuleObject<FlowMediaSourceFactory>

    init(_ vtable: FlowMediaSource, opened: URL, factory: ModuleObject<FlowMediaSourceFactory>) throws(NativeModuleError) {
        // Before any stored property, so a throw runs no deinit.
        guard vtable.read != nil else {
            vtable.destroy?(vtable.ctx)
            throw .missingFunction("FlowMediaSource.read")
        }
        self.vtable = vtable
        self.factory = factory
        url = vtable.url.flatMap { URL(string: $0(vtable.ctx).string) } ?? opened
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    var isSeekable: Bool {
        (vtable.is_seekable?(vtable.ctx) ?? 0) != 0
    }

    var length: Int64? {
        guard let length = vtable.length?(vtable.ctx), length >= 0 else { return nil }
        return length
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        let vtable = vtable
        var count: Int64 = 0
        let (_, message) = withModuleError { error in
            count = vtable.read?(vtable.ctx, buffer.baseAddress, UInt64(buffer.count), offset, error) ?? Int64(FLOW_ERROR_FAILED)
            return FLOW_OK
        }
        guard count >= 0 else { throw NativeModuleError.failed(code: Int32(clamping: count), message: message) }
        guard count <= buffer.count else { throw NativeModuleError.invalid("read \(count) bytes into \(buffer.count)") }
        return Int(count)
    }

    func cancel() {
        vtable.cancel?(vtable.ctx)
    }
}

/// A MediaSource as the FlowMediaSource Flow passes to a demuxer, at an address that stays while this lives.
final class MediaSourceBridge {
    let source: any MediaSource
    let vtable: UnsafeMutablePointer<FlowMediaSource>
    private let url: FlowStr

    init(_ source: any MediaSource) {
        self.source = source
        let text = Array(source.url.absoluteString.utf8)
        let url = UnsafeMutablePointer<CChar>.allocate(capacity: max(text.count, 1))
        for (index, byte) in text.enumerated() {
            url[index] = CChar(bitPattern: byte)
        }
        self.url = FlowStr(data: url, length: UInt64(text.count))
        vtable = .allocate(capacity: 1)
        var flow = FlowMediaSource.empty()
        flow.url = { ctx in MediaSourceBridge.from(ctx).url }
        flow.is_seekable = { ctx in MediaSourceBridge.from(ctx).source.isSeekable ? 1 : 0 }
        flow.length = { ctx in MediaSourceBridge.from(ctx).source.length ?? -1 }
        flow.read = { ctx, buffer, count, offset, failure in
            let source = MediaSourceBridge.from(ctx).source
            do {
                return try Int64(source.read(into: UnsafeMutableRawBufferPointer(start: buffer, count: buffer == nil ? 0 : Int(clamping: count)), at: offset))
            } catch {
                withFlowStr(String(describing: error)) { NativeHost.set(failure, $0) }
                return Int64(FLOW_ERROR_FAILED)
            }
        }
        flow.cancel = { ctx in MediaSourceBridge.from(ctx).source.cancel() }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
        url.data.map { UnsafeMutablePointer(mutating: $0).deallocate() }
    }

    /// For FlowMediaOpener: a copy whose `destroy` releases this bridge, which the copy keeps.
    func retainedVTable() -> FlowMediaSource {
        var flow = vtable.pointee
        flow.ctx = Unmanaged.passRetained(self).toOpaque()
        flow.destroy = { ctx in
            guard let ctx else { return }
            Unmanaged<MediaSourceBridge>.fromOpaque(ctx).release()
        }
        return flow
    }

    private static func from(_ ctx: UnsafeMutableRawPointer?) -> MediaSourceBridge {
        // swiftlint:disable:next force_unwrapping - Flow sets ctx; a module passes back what it was given.
        Unmanaged<MediaSourceBridge>.fromOpaque(ctx!).takeUnretainedValue()
    }
}

/// A MediaOpener as FlowMediaOpener, at an address that stays while this lives.
final class MediaOpenerBridge {
    // swiftlint:disable:next force_unwrapping - `destroy` is a stored field of the C struct.
    static let sizeThroughDestroy = MemoryLayout<FlowMediaSource>.offset(of: \FlowMediaSource.destroy)! + MemoryLayout<Int>.size

    let opener: any MediaOpener
    let vtable: UnsafeMutablePointer<FlowMediaOpener>

    init(_ opener: any MediaOpener) {
        self.opener = opener
        vtable = .allocate(capacity: 1)
        var flow = FlowMediaOpener.empty()
        flow.open = { ctx, url, source, failure in
            // swiftlint:disable:next force_unwrapping - Flow sets ctx; a module passes back what it was given.
            let opener = Unmanaged<MediaOpenerBridge>.fromOpaque(ctx!).takeUnretainedValue().opener
            guard let source else { return FLOW_ERROR_FAILED }
            do {
                // Without room up to `destroy`, the module could neither read the source nor release the bridge.
                guard Int(source.pointee.size) >= MediaOpenerBridge.sizeThroughDestroy else {
                    throw NativeModuleError.invalid("FlowMediaSource.size \(source.pointee.size) is too small")
                }
                guard let target = URL(string: url.string) else { throw NativeModuleError.invalid("invalid URL \(url.string)") }
                try MediaSourceBridge(opener.open(target)).retainedVTable().write(to: source)
                return FLOW_OK
            } catch {
                withFlowStr(String(describing: error)) { NativeHost.set(failure, $0) }
                return FLOW_ERROR_FAILED
            }
        }
        vtable.initialize(to: flow)
        vtable.pointee.ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit {
        vtable.deallocate()
    }
}
