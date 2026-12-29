/// Why a registry refused a registration (docs/architecture/modules.md#module-api).
public enum RegistrationError: Error, Sendable, Equatable {
    /// A property, command, or runtime of this name or `RuntimeID` is registered.
    case duplicate(String)
    /// The owner was deactivated: its registries accept nothing more.
    case revoked
    /// The host provides no registry of this type, e.g. no UI in a benchmark.
    case unavailable(String)
}

/// Adds properties, commands, and default key bindings to the player for one owner, a module or the frontend; revoking
/// the owner removes them all (docs/architecture/player-api.md#commands-and-properties).
///
/// ```swift
/// let deband = PropertyKey<Bool>("render.deband")
/// try context.vocabulary.register(PropertyDescriptor(deband, default: false, savable: true, summary: "…"))
/// try context.vocabulary.register(CommandKey<Void>("deband.reset"), summary: "Turns deband off.") { … }
/// ```
@MainActor
public protocol VocabularyRegistry {
    /// After the properties registered before it. A savable property starts with its value in settings.json.
    /// Throws `.duplicate` if a property of the name is registered.
    func register(_ property: PropertyDescriptor) throws(RegistrationError)
    /// Writes a property this owner registered, read-only ones included; normalizes, never throws. Does nothing for
    /// other properties.
    func publish<Value>(_ key: PropertyKey<Value>, _ value: Value)
    /// A command with a text form for key bindings and `PlayerAPI.execute(_:)`; `arguments` and `summary` are its help
    /// text, as in `CommandDescriptor`, and `parse` returns `nil` for invalid words. Throws `.duplicate` if a command of
    /// the name exists.
    func register<Arguments>(
        _ command: CommandKey<Arguments>,
        arguments: String,
        summary: String,
        parse: @escaping @Sendable ([String]) -> Arguments?,
        handler: @escaping @MainActor (Arguments) async throws -> Void
    ) throws(RegistrationError)
    /// A default key binding, after the built-in ones and under the user's input.conf; replaces an earlier default
    /// binding of the same key.
    func bind(_ binding: InputBinding) throws(RegistrationError)
}

extension VocabularyRegistry {
    /// A command without arguments.
    public func register(
        _ command: CommandKey<Void>,
        summary: String,
        handler: @escaping @MainActor () async throws -> Void
    ) throws(RegistrationError) {
        try register(command, arguments: "", summary: summary, parse: { $0.isEmpty ? () : nil }, handler: handler)
    }
}
