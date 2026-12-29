public import FlowPlayerAPI

/// One owner's `VocabularyRegistry`: a module or the frontend (docs/architecture/player-api.md#commands-and-properties).
/// `revoke()` removes what it registered; afterwards registering throws `.revoked` and publishing does nothing.
@MainActor
public final class VocabularyRegistrar: VocabularyRegistry {
    /// For logs and errors, e.g. a module id.
    public let owner: String
    public private(set) var isRevoked = false
    private weak var controller: PlayerController?
    fileprivate(set) var properties: [String] = []
    fileprivate(set) var commands: [String] = []
    fileprivate(set) var bindings: [InputBinding] = []

    fileprivate init(owner: String, controller: PlayerController) {
        self.owner = owner
        self.controller = controller
    }

    public func register(_ property: PropertyDescriptor) throws(RegistrationError) {
        try live().register(property, for: self)
    }

    public func publish<Value>(_ key: PropertyKey<Value>, _ value: Value) {
        guard !isRevoked, properties.contains(key.name) else { return }
        controller?.publish(key, value)
    }

    public func register<Arguments>(
        _ command: CommandKey<Arguments>,
        arguments: String,
        summary: String,
        parse: @escaping @Sendable ([String]) -> Arguments?,
        handler: @escaping @MainActor (Arguments) async throws -> Void
    ) throws(RegistrationError) {
        let descriptor = CommandDescriptor(command, arguments: arguments, summary: summary, parse: parse)
        try live().register(descriptor, handler: PlayerController.erase(command, handler), for: self)
    }

    public func bind(_ binding: InputBinding) throws(RegistrationError) {
        try live().bind(binding, for: self)
    }

    public func revoke() {
        guard !isRevoked else { return }
        isRevoked = true
        controller?.revoke(self)
    }

    private func live() throws(RegistrationError) -> PlayerController {
        guard !isRevoked, let controller else { throw .revoked }
        return controller
    }
}

extension PlayerController {
    /// A registrar for `owner`'s properties, commands, and default bindings; its default bindings come after those of
    /// owners made before it.
    public func makeRegistrar(owner: String) -> VocabularyRegistrar {
        let registrar = VocabularyRegistrar(owner: owner, controller: self)
        registrars.append(registrar)
        return registrar
    }

    fileprivate func register(_ descriptor: PropertyDescriptor, for registrar: VocabularyRegistrar) throws(RegistrationError) {
        guard store.register(descriptor) else { throw .duplicate(descriptor.name) }
        registrar.properties.append(descriptor.name)
        // The settings files were applied before it existed.
        guard descriptor.isSavable, let storage = store.storage(named: descriptor.name) else { return }
        if let value = userSettings[descriptor.name] { _ = storage.store(value, in: .user) }
        if let value = fileOverrides[descriptor.name] { _ = storage.store(value, in: .file) }
    }

    fileprivate func register(
        _ command: CommandDescriptor,
        handler: @escaping @MainActor (any Sendable) async throws -> Void,
        for registrar: VocabularyRegistrar
    ) throws(RegistrationError) {
        guard handlers[command.name] == nil, !catalog.commands.contains(where: { $0.name == command.name }) else {
            throw .duplicate(command.name)
        }
        catalog.commands.append(command)
        handlers[command.name] = handler
        registrar.commands.append(command.name)
    }

    fileprivate func bind(_ binding: InputBinding, for registrar: VocabularyRegistrar) {
        registrar.bindings.bind(binding)
        updateBindings()
    }

    fileprivate func revoke(_ registrar: VocabularyRegistrar) {
        registrars.removeAll { $0 === registrar }
        for name in registrar.properties {
            store.unregister(name)
        }
        for name in registrar.commands {
            handlers[name] = nil
            catalog.commands.removeAll { $0.name == name }
        }
        if !registrar.bindings.isEmpty {
            updateBindings()
        }
    }
}
