import Metal
import Testing

/// Cached: the device is looked up once per process.
private let hasMetal4 = MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true

extension Trait where Self == ConditionTrait {
    /// Skips without a Metal 4 GPU, as on a virtual machine's paravirtual GPU.
    static var requiresMetal4: Self { .enabled(if: hasMetal4, "Requires a Metal 4 GPU") }
}
