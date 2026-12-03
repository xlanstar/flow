import Testing

extension Trait where Self == ConditionTrait {
    /// Skips where `Metal4Context` cannot be made, as on a virtual machine's paravirtual GPU.
    static var requiresMetal4: Self { .enabled(if: sharedContext != nil, "Requires a Metal 4 GPU") }
}
