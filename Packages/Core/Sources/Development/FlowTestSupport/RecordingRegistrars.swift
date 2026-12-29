import FlowMedia
public import FlowModuleAPI
public import FlowPlayerAPI

/// Records a module's registrations, so module tests need no kernel target (docs/architecture/packages.md#dependency-direction).
///
/// ```swift
/// let registrar = RecordingComponentRegistrar()
/// try FileModule().activate(registrar.context)
/// #expect(registrar.mediaSources.map(\.schemes) == [["file"]])
/// ```
@MainActor
public final class RecordingComponentRegistrar: ComponentRegistry {
    public private(set) var mediaSources: [any MediaSourceFactory] = []
    public private(set) var demuxers: [any DemuxerFactory] = []
    public private(set) var videoDecoders: [any VideoDecoderFactory] = []
    public private(set) var audioDecoders: [any AudioDecoderFactory] = []
    public private(set) var subtitleDecoders: [any SubtitleDecoderFactory] = []
    public private(set) var subtitleRenderers: [any SubtitleRendererFactory] = []
    public private(set) var audioOutputs: [any AudioOutputFactory] = []
    public private(set) var presenters: [any PresenterFactory] = []
    public private(set) var nodeRuntimes: [any NodeRuntime] = []
    public private(set) var renderNodes: [any RenderNode] = []
    public private(set) var nodeTypes: [any NodeType] = []
    /// `context.vocabulary`.
    public let vocabulary = RecordingVocabularyRegistrar()
    /// `context.storage`.
    public let storage: TemporaryModuleStorage
    private let player: (any PlayerAPI)?

    /// - Parameters:
    ///   - player: `context.player`; traps when `nil` and a module uses it.
    ///   - storage: `context.storage`.
    public init(player: (any PlayerAPI)? = nil, storage: TemporaryModuleStorage = TemporaryModuleStorage()) {
        self.player = player
        self.storage = storage
    }

    /// What a module activates with.
    public var context: ModuleContext {
        ModuleContext(components: self, vocabulary: vocabulary, player: player ?? UnusedPlayer(), registries: [storage])
    }

    /// First registered `DisplayRuntime`.
    public var displayRuntime: (any DisplayRuntime)? {
        nodeRuntimes.lazy.compactMap { $0 as? any DisplayRuntime }.first
    }

    public func register(_ factory: any MediaSourceFactory) { mediaSources.append(factory) }
    public func register(_ factory: any DemuxerFactory) { demuxers.append(factory) }
    public func register(_ factory: any VideoDecoderFactory) { videoDecoders.append(factory) }
    public func register(_ factory: any AudioDecoderFactory) { audioDecoders.append(factory) }
    public func register(_ factory: any SubtitleDecoderFactory) { subtitleDecoders.append(factory) }
    public func register(_ factory: any SubtitleRendererFactory) { subtitleRenderers.append(factory) }
    public func register(_ factory: any AudioOutputFactory) { audioOutputs.append(factory) }
    public func register(_ factory: any PresenterFactory) { presenters.append(factory) }
    public func unregister(_ node: any RenderNode) { renderNodes.removeAll { $0 === node } }

    /// Rejects a second node with the same `descriptor.id`, as the host does.
    public func register(_ node: any RenderNode) throws(RegistrationError) {
        let id = node.descriptor.id
        guard !renderNodes.contains(where: { $0.descriptor.id == id }) else { throw .duplicate(id) }
        renderNodes.append(node)
    }

    /// Rejects a second runtime with the same `id`, as the host does.
    public func register(_ runtime: any NodeRuntime) throws(RegistrationError) {
        guard !nodeRuntimes.contains(where: { $0.id == runtime.id }) else { throw .duplicate(runtime.id.rawValue) }
        nodeRuntimes.append(runtime)
    }

    /// Checks the parameters and rejects a second node type with the same `id`, as the host does.
    public func register(_ type: any NodeType) throws(RegistrationError) {
        if let problem = type.parameterProblem { preconditionFailure(problem) }
        guard !nodeTypes.contains(where: { $0.id == type.id }) else { throw .duplicate(type.id) }
        nodeTypes.append(type)
    }

    public func unregister(_ type: any NodeType) { nodeTypes.removeAll { $0.id == type.id } }
}

/// Records a module's properties, commands, and bindings; ignores `publish`.
@MainActor
public final class RecordingVocabularyRegistrar: VocabularyRegistry {
    public private(set) var properties: [PropertyDescriptor] = []
    public private(set) var commands: [CommandDescriptor] = []
    public private(set) var bindings: [InputBinding] = []

    /// Rejects a second property of the name, as the player does.
    public func register(_ property: PropertyDescriptor) throws(RegistrationError) {
        guard !properties.contains(where: { $0.name == property.name }) else { throw .duplicate(property.name) }
        properties.append(property)
    }

    public func publish<Value>(_ key: PropertyKey<Value>, _ value: Value) {}

    /// Rejects a second command of the name, as the player does.
    public func register<Arguments>(
        _ command: CommandKey<Arguments>,
        arguments: String,
        summary: String,
        parse: @escaping @Sendable ([String]) -> Arguments?,
        handler: @escaping @MainActor (Arguments) async throws -> Void
    ) throws(RegistrationError) {
        guard !commands.contains(where: { $0.name == command.name }) else { throw .duplicate(command.name) }
        commands.append(CommandDescriptor(command, arguments: arguments, summary: summary, parse: parse))
    }

    public func bind(_ binding: InputBinding) { bindings.append(binding) }
}

/// `RecordingComponentRegistrar.context.player` without a player: module tests that need one pass it.
@MainActor
private final class UnusedPlayer: PlayerAPI {
    var properties: [PropertyDescriptor] { unused() }
    var commands: [CommandDescriptor] { unused() }
    var bindings: [InputBinding] { unused() }
    var statistics: PlayerStatistics { unused() }
    func value<Value>(of key: PropertyKey<Value>) -> Value { unused() }
    func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError) { unused() }
    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken { unused() }
    func value(ofProperty name: String) -> PropertyValue? { unused() }
    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken { unused() }
    func set(property name: String, to value: PropertyValue) throws(PropertyError) { unused() }
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws { unused() }
    func execute(_ command: InputCommand) async throws { unused() }
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken { unused() }
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail? { unused() }

    private func unused() -> Never {
        preconditionFailure("RecordingComponentRegistrar has no player")
    }
}
