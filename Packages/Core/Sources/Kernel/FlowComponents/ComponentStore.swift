public import FlowModuleAPI
public import FlowPlayerAPI

/// Who registered a component. Compared by identity; preference comes from `ComponentStore.owners`.
public struct RegistrationOwner: Sendable, Hashable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

/// A registered component (`ComponentStore.registrations(_:)`).
public struct Registration<Value> {
    public var value: Value
    public var owner: RegistrationOwner
    /// Unique to this registration: registering the same value again gives another.
    public var number: Int
}

extension Registration: Sendable where Value: Sendable {}

/// All registered implementations, ordered by owner preference (docs/architecture/engine.md#decoding).
///
/// Read by `FlowEngine` when choosing components; written through owner-scoped `ComponentRegistrar`s so a module's
/// registrations can be revoked together, including what it registered elsewhere (`ComponentRegistrar.onRevoke`).
@MainActor
public final class ComponentStore {
    /// Where `add(_:at:)` places an owner in `owners`.
    public enum Position: Sendable, Hashable {
        case first
        case last
        case before(RegistrationOwner)
        case after(RegistrationOwner)
    }

    private struct Entry {
        var owner: RegistrationOwner
        var sequence: Int
        /// The component protocol it was registered as, e.g. `any DemuxerFactory`: a value may conform to several.
        var type: ObjectIdentifier
        var value: Any
    }

    // One storage for every kind, so revoking and `missing` need no per-kind code.
    private var entries: [Entry] = []
    private var sequence = 0
    private var ranks: [RegistrationOwner: Int] = [:]
    /// Bumped by `removeAll(ownedBy:)`, which revokes the `ComponentRegistrar`s handed out before.
    private var generations: [RegistrationOwner: Int] = [:]
    private var revocations: [RegistrationOwner: [@MainActor () -> Void]] = [:]

    /// Increments on every change.
    public private(set) var revision = 0 {
        didSet {
            for observer in observers.values { observer() }
        }
    }

    private var observers: [Int: @MainActor () -> Void] = [:]
    private var nextObserver = 0

    /// Owner preference, most preferred first. Owners not listed rank after all listed ones.
    public private(set) var owners: [RegistrationOwner] = [] {
        didSet { ranks = Dictionary(uniqueKeysWithValues: owners.enumerated().map { ($1, $0) }) }
    }

    public init() {}

    /// Calls `handler` after every change (registration, revocation, preference order) until the token is cancelled or
    /// released.
    public func observe(_ handler: @escaping @MainActor () -> Void) -> ObserverToken {
        nextObserver += 1
        let id = nextObserver
        observers[id] = handler
        return ObserverToken { [weak self] in self?.observers[id] = nil }
    }

    /// Places `owner` at `position`; an owner already listed moves. The reference owner of `.before` or `.after` must be listed.
    public func add(_ owner: RegistrationOwner, at position: Position = .last) {
        var owners = owners
        owners.removeAll { $0 == owner }
        func index(of reference: RegistrationOwner) -> Int {
            guard let index = owners.firstIndex(of: reference) else { preconditionFailure("\(reference.id) is not in owners") }
            return index
        }
        let destination = switch position {
        case .first: 0
        case .last: owners.endIndex
        case .before(let reference): index(of: reference)
        case .after(let reference): index(of: reference) + 1
        }
        owners.insert(owner, at: destination)
        self.owners = owners
        revision += 1
    }

    /// Replaces the preference order. `owners` must not contain duplicates.
    public func setOrder(_ owners: [RegistrationOwner]) {
        precondition(Set(owners).count == owners.count, "duplicate owners")
        self.owners = owners
        revision += 1
    }

    /// Drops `owner` from `owners`; its registrations stay and rank after listed owners.
    public func remove(_ owner: RegistrationOwner) {
        owners.removeAll { $0 == owner }
        revision += 1
    }

    /// Registration handle whose entries are tagged with `owner`; valid until `removeAll(ownedBy: owner)`.
    public func makeRegistrar(owner: RegistrationOwner) -> ComponentRegistrar {
        ComponentRegistrar(store: self, owner: owner, generation: generations[owner, default: 0])
    }

    /// Revokes everything `owner` registered and every `ComponentRegistrar` handed out for it, then runs its `onRevoke`
    /// actions, last first. Its place in `owners` stays.
    public func removeAll(ownedBy owner: RegistrationOwner) {
        generations[owner, default: 0] += 1
        entries.removeAll { $0.owner == owner }
        revision += 1
        for revoke in (revocations.removeValue(forKey: owner) ?? []).reversed() {
            revoke()
        }
    }

    /// What is registered as `type`, e.g. `(any DemuxerFactory).self`, in preference order: by the owner's place in
    /// `owners`, then by registration order.
    public func components<Value>(_ type: Value.Type) -> [Value] {
        entries(of: type).compactMap { $0.value as? Value }
    }

    /// `components(_:)` with who registered each and when.
    public func registrations<Value>(_ type: Value.Type) -> [Registration<Value>] {
        entries(of: type).compactMap { entry in (entry.value as? Value).map { Registration(value: $0, owner: entry.owner, number: entry.sequence) } }
    }

    private func entries(of type: Any.Type) -> [Entry] {
        let key = ObjectIdentifier(type)
        let unlisted = owners.count
        return entries
            .filter { $0.type == key }
            .sorted { (ranks[$0.owner] ?? unlisted, $0.sequence) < (ranks[$1.owner] ?? unlisted, $1.sequence) }
    }

    public var mediaSourceFactories: [any MediaSourceFactory] { components((any MediaSourceFactory).self) }
    public var demuxerFactories: [any DemuxerFactory] { components((any DemuxerFactory).self) }
    public var videoDecoderFactories: [any VideoDecoderFactory] { components((any VideoDecoderFactory).self) }
    public var audioDecoderFactories: [any AudioDecoderFactory] { components((any AudioDecoderFactory).self) }
    public var subtitleDecoderFactories: [any SubtitleDecoderFactory] { components((any SubtitleDecoderFactory).self) }
    public var subtitleRendererFactories: [any SubtitleRendererFactory] { components((any SubtitleRendererFactory).self) }
    public var audioOutputFactories: [any AudioOutputFactory] { components((any AudioOutputFactory).self) }
    public var presenterFactories: [any PresenterFactory] { components((any PresenterFactory).self) }
    public var nodeRuntimes: [any NodeRuntime] { components((any NodeRuntime).self) }
    /// Modules' nodes, in preference order (docs/architecture/rendering.md#runtime-interface).
    public var renderNodes: [any RenderNode] { components((any RenderNode).self) }
    /// Node types for `render.frame-nodes` and `render.display-nodes`, in preference order.
    public var nodeTypes: [any NodeType] { components((any NodeType).self) }

    /// Registered `DisplayRuntime`s, in order.
    public var displayRuntimes: [any DisplayRuntime] {
        nodeRuntimes.compactMap { $0 as? any DisplayRuntime }
    }

    /// Registered `ImageRuntime`s, in order.
    public var imageRuntimes: [any ImageRuntime] {
        nodeRuntimes.compactMap { $0 as? any ImageRuntime }
    }

    /// Registered `FrameRuntime`s, in order; `runtime(_:)` finds one by id.
    public var frameRuntimes: [any FrameRuntime] {
        nodeRuntimes.compactMap { $0 as? any FrameRuntime }
    }

    /// The runtime registered with `id`; there is at most one.
    public func runtime(_ id: RuntimeID) -> (any NodeRuntime)? {
        for entry in entries {
            if let runtime = entry.value as? any NodeRuntime, runtime.id == id { return runtime }
        }
        return nil
    }

    /// The node type registered with `id`; there is at most one.
    public func nodeType(_ id: String) -> (any NodeType)? {
        for entry in entries {
            if let type = entry.value as? any NodeType, type.id == id { return type }
        }
        return nil
    }

    /// The kinds in `required` nothing provides, in order. `excluding` counts as if `owner` registered nothing, e.g. to
    /// check a deactivation first.
    public func missing(_ required: [ComponentKind], excluding owner: RegistrationOwner? = nil) -> [ComponentKind] {
        required.filter { kind in
            !entries.contains { $0.owner != owner && Self.provides(kind, $0) }
        }
    }

    private static func provides(_ kind: ComponentKind, _ entry: Entry) -> Bool {
        func registered(as type: Any.Type) -> Bool { entry.type == ObjectIdentifier(type) }
        return switch kind {
        case .mediaSource: registered(as: (any MediaSourceFactory).self)
        case .demuxer: registered(as: (any DemuxerFactory).self)
        case .videoDecoder: registered(as: (any VideoDecoderFactory).self)
        case .audioDecoder: registered(as: (any AudioDecoderFactory).self)
        case .audioOutput: registered(as: (any AudioOutputFactory).self)
        case .subtitleDecoder: registered(as: (any SubtitleDecoderFactory).self)
        case .subtitleRenderer: registered(as: (any SubtitleRendererFactory).self)
        case .presenter: registered(as: (any PresenterFactory).self)
        case .displayRuntime: entry.value is any DisplayRuntime
        case .imageRenderer: entry.value is any ImageRuntime
        }
    }

    fileprivate func isRevoked(_ owner: RegistrationOwner, generation: Int) -> Bool {
        generations[owner, default: 0] != generation
    }

    fileprivate func add<Value>(_ value: Value, as type: Value.Type, owner: RegistrationOwner, generation: Int) throws(RegistrationError) {
        guard !isRevoked(owner, generation: generation) else { throw .revoked }
        sequence += 1
        entries.append(Entry(owner: owner, sequence: sequence, type: ObjectIdentifier(type), value: value))
        revision += 1
    }

    fileprivate func remove<Value>(
        _ type: Value.Type,
        owner: RegistrationOwner,
        generation: Int,
        where matches: (Value) -> Bool
    ) throws(RegistrationError) {
        guard !isRevoked(owner, generation: generation) else { throw .revoked }
        let count = entries.count
        let key = ObjectIdentifier(type)
        entries.removeAll { $0.owner == owner && $0.type == key && ($0.value as? Value).map(matches) == true }
        if entries.count != count { revision += 1 }
    }

    fileprivate func onRevoke(_ owner: RegistrationOwner, generation: Int, _ revoke: @escaping @MainActor () -> Void) {
        guard !isRevoked(owner, generation: generation) else { return revoke() }
        revocations[owner, default: []].append(revoke)
    }
}

/// Owner-scoped registration handle; `ModuleContext.components`. Revoked by `ComponentStore.removeAll(ownedBy:)`,
/// after which every registration throws `.revoked`.
@MainActor
public struct ComponentRegistrar: ComponentRegistry {
    private let store: ComponentStore
    public let owner: RegistrationOwner
    private let generation: Int

    init(store: ComponentStore, owner: RegistrationOwner, generation: Int) {
        self.store = store
        self.owner = owner
        self.generation = generation
    }

    public var isRevoked: Bool { store.isRevoked(owner, generation: generation) }

    /// Runs `revoke` when this handle is revoked, e.g. to remove what the owner registered in another registry; at once
    /// if it already is.
    public func onRevoke(_ revoke: @escaping @MainActor () -> Void) {
        store.onRevoke(owner, generation: generation, revoke)
    }

    public func register(_ factory: any MediaSourceFactory) throws(RegistrationError) { try add(factory, as: (any MediaSourceFactory).self) }
    public func register(_ factory: any DemuxerFactory) throws(RegistrationError) { try add(factory, as: (any DemuxerFactory).self) }
    public func register(_ factory: any VideoDecoderFactory) throws(RegistrationError) { try add(factory, as: (any VideoDecoderFactory).self) }
    public func register(_ factory: any AudioDecoderFactory) throws(RegistrationError) { try add(factory, as: (any AudioDecoderFactory).self) }
    public func register(_ factory: any SubtitleDecoderFactory) throws(RegistrationError) { try add(factory, as: (any SubtitleDecoderFactory).self) }
    public func register(_ factory: any SubtitleRendererFactory) throws(RegistrationError) { try add(factory, as: (any SubtitleRendererFactory).self) }
    public func register(_ factory: any AudioOutputFactory) throws(RegistrationError) { try add(factory, as: (any AudioOutputFactory).self) }
    public func register(_ factory: any PresenterFactory) throws(RegistrationError) { try add(factory, as: (any PresenterFactory).self) }

    public func register(_ runtime: any NodeRuntime) throws(RegistrationError) {
        guard !isRevoked else { throw .revoked }
        guard store.runtime(runtime.id) == nil else { throw .duplicate(runtime.id.rawValue) }
        try add(runtime, as: (any NodeRuntime).self)
    }

    public func register(_ node: any RenderNode) throws(RegistrationError) {
        guard !isRevoked else { throw .revoked }
        let id = node.descriptor.id
        // `render.scale` and the like choose a node by id.
        guard !store.renderNodes.contains(where: { $0.descriptor.id == id }) else { throw .duplicate(id) }
        try add(node, as: (any RenderNode).self)
    }

    public func unregister(_ node: any RenderNode) throws(RegistrationError) {
        try store.remove((any RenderNode).self, owner: owner, generation: generation) { $0 === node }
    }

    public func register(_ type: any NodeType) throws(RegistrationError) {
        if let problem = type.parameterProblem { preconditionFailure(problem) }
        guard !isRevoked else { throw .revoked }
        guard store.nodeType(type.id) == nil else { throw .duplicate(type.id) }
        try add(type, as: (any NodeType).self)
    }

    public func unregister(_ type: any NodeType) throws(RegistrationError) {
        let id = type.id
        try store.remove((any NodeType).self, owner: owner, generation: generation) { $0.id == id }
    }

    private func add<Value>(_ value: Value, as type: Value.Type) throws(RegistrationError) {
        try store.add(value, as: type, owner: owner, generation: generation)
    }
}
