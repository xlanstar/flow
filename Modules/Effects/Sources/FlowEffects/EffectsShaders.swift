import Foundation
import Metal
import Synchronization

/// Why an effect cannot run.
public enum EffectsError: Error, Sendable, Equatable {
    /// No Metal device, or it lacks Metal 4.
    case unsupportedDevice
    /// `FlowEffects.metallib` is missing from the bundle.
    case missingShaderLibrary
    case resourceCreation(String)
}

/// The module's shader library on one device, loaded when a node first needs a function, so activation loads nothing.
final class EffectsShaders: Sendable {
    let device: any MTLDevice
    private let library = Mutex<(any MTLLibrary)?>(nil)

    init() throws(EffectsError) {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else { throw .unsupportedDevice }
        self.device = device
    }

    /// Any thread but Render, concurrently too (`Metal4SamplerNode.prepare(device:)`): the library loads once, under its
    /// lock. Function `name`, specialized by `constants`, on `device` only.
    func function(_ name: String, constants: MTLFunctionConstantValues? = nil, on device: any MTLDevice) throws(EffectsError)
        -> MTL4FunctionDescriptor {
        guard device.registryID == self.device.registryID else { throw .unsupportedDevice }
        let base = MTL4LibraryFunctionDescriptor()
        base.name = name
        base.library = try loaded()
        guard let constants else { return base }
        let function = MTL4SpecializedFunctionDescriptor()
        function.functionDescriptor = base
        function.constantValues = constants
        return function
    }

    private func loaded() throws(EffectsError) -> any MTLLibrary {
        try library.withLock { library throws(EffectsError) in
            if let library { return library }
            // Built at compile time by MetalLibraryPlugin; never compiled from source at run time (PERF-02).
            guard let url = Bundle.module.url(forResource: "FlowEffects", withExtension: "metallib"),
                  let loaded = try? device.makeLibrary(URL: url) else { throw .missingShaderLibrary }
            library = loaded
            return loaded
        }
    }
}
