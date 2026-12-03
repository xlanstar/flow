/// Hands a non-Sendable value to the Render thread; callers keep to the protocol's per-thread contract.
struct RenderHandoff<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}
