import FlowSampling
import Testing

/// Virtual machines report no instructions or cycles; by the time tests are planned this process has run millions.
private let hasCPUCounters = ((try? ProcessSampler.sample().instructions) ?? 0) > 0

extension Trait where Self == ConditionTrait {
    /// Skips where the kernel reports no CPU instruction and cycle counts, as in a virtual machine.
    static var requiresCPUCounters: Self { .enabled(if: hasCPUCounters, "Requires CPU instruction and cycle counters") }
}
