/// Properties and default key bindings a frontend owns (e.g. its window's), registered under the `frontend` owner
/// through the same `VocabularyRegistry` modules use (docs/architecture/player-api.md#commands-and-properties); the core
/// never reads them.
public struct FrontendVocabulary: Sendable {
    /// Registered after the built-in properties, in order; names must not repeat.
    public var properties: [PropertyDescriptor]
    /// After the built-in defaults, under the user's input.conf.
    public var bindings: [InputBinding]

    public init(properties: [PropertyDescriptor] = [], bindings: [InputBinding] = []) {
        self.properties = properties
        self.bindings = bindings
    }

    /// Registers everything in `registry`, in order.
    @MainActor
    public func register(in registry: any VocabularyRegistry) throws(RegistrationError) {
        for property in properties {
            try registry.register(property)
        }
        for binding in bindings {
            try registry.bind(binding)
        }
    }
}
