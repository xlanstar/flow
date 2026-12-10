// FlowHost as this image's unspecialized generic code sees it, for SDKModuleTests: that code takes the size from the type
// metadata, which Swift shares in the process by the struct's tag, so an image built with another header revision must
// get its own. Built into SDKModule.swift's fixture and into the swift-template's built with a grown FlowHost.
import FlowModuleABI

@inline(never) @_optimize(none)
private func genericSize<T>(_: T.Type) -> Int {
    MemoryLayout<T>.size
}

@inline(never) @_optimize(none)
private func genericCopy<T>(_ destination: UnsafeMutablePointer<T>, _ source: UnsafePointer<T>) {
    destination.pointee = source.pointee
}

/// FlowHost's size in generic code if `generic`, else as this image was compiled.
@_cdecl("flow_test_host_size")
public func flowTestHostSize(_ generic: Bool) -> Int {
    generic ? genericSize(FlowHost.self) : MemoryLayout<FlowHost>.size
}

/// Whether a generic copy of a FlowHost leaves the bytes after it alone.
@_cdecl("flow_test_host_copy_keeps_the_next_bytes")
public func flowTestHostCopyKeepsTheNextBytes() -> Bool {
    // Room for a copy of any size Flow's or a module's header could give FlowHost.
    let capacity = 1024
    let source = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    let destination = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    defer {
        source.deallocate()
        destination.deallocate()
    }
    source.initializeMemory(as: UInt8.self, repeating: 0x55, count: capacity)
    destination.initializeMemory(as: UInt8.self, repeating: 0xAA, count: capacity)
    genericCopy(destination.assumingMemoryBound(to: FlowHost.self), source.assumingMemoryBound(to: FlowHost.self))
    let size = MemoryLayout<FlowHost>.size
    return UnsafeRawBufferPointer(start: destination + size, count: capacity - size).allSatisfy { $0 == 0xAA }
}
