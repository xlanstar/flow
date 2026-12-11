import FlowModuleABI
import Synchronization

/// A vtable the module made: `ctx`, functions, and `destroy`.
protocol ModuleVTable: ABIStruct {
    var ctx: UnsafeMutableRawPointer! { get }
    var destroy: (@convention(c) (UnsafeMutableRawPointer?) -> Void)! { get }
}

extension FlowMediaSourceFactory: ModuleVTable {}
extension FlowDemuxerFactory: ModuleVTable {}
extension FlowVideoDecoderFactory: ModuleVTable {}
extension FlowAudioDecoderFactory: ModuleVTable {}
extension FlowSubtitleDecoderFactory: ModuleVTable {}
extension FlowDisplayNode: ModuleVTable {}
extension FlowFrameNode: ModuleVTable {}
extension FlowNodeType: ModuleVTable {}

/// A factory the module registered. `destroy` runs when the last holder lets go, so after every call returned; the
/// objects it made hold it too, so after they are destroyed.
// @unchecked Sendable: `vtable` is immutable, and the ABI lets its functions run on the threads its rules name.
final class ModuleObject<VTable: ModuleVTable>: @unchecked Sendable {
    let vtable: VTable
    private let owned = Atomic<Bool>(true)
    /// Holds `FlowModule.destroy` off until after this `destroy`.
    private let lifetime: ModuleLifetime
    /// Released after this `destroy`: the factory that made the object, e.g. a node's FlowNodeType.
    private let maker: AnyObject?

    init(_ vtable: VTable, lifetime: ModuleLifetime, maker: AnyObject? = nil) {
        self.vtable = vtable
        self.lifetime = lifetime
        self.maker = maker
    }

    /// Leaves `destroy` to the module, as for a factory Flow did not take.
    func disown() {
        owned.store(false, ordering: .relaxed)
    }

    deinit {
        if owned.load(ordering: .relaxed) { vtable.destroy?(vtable.ctx) }
    }
}

/// Calls `FlowModule.destroy` once the module's image is retired and every factory, object, and reference made from it
/// is gone: each holds this, as does `NativeHost` until `LoadedImage` retires the image. Runs on the thread that lets go
/// last.
// @unchecked Sendable: `module` is written once, on the main thread, after the entry point (whose references may already
// hold this) and before `LoadedImage` gives up the host's count, after which alone `deinit` can run.
package final class ModuleLifetime: @unchecked Sendable {
    /// What the entry point filled in; `nil` if it failed, which leaves nothing to destroy.
    var module: FlowModuleABI.FlowModule?

    deinit {
        guard let module else { return }
        module.destroy?(module.ctx)
    }
}
