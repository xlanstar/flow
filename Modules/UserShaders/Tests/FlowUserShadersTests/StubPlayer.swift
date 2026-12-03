import FlowMedia
import FlowPlayerAPI
import FlowTestSupport

/// The properties a module registered on `vocabulary`, set and observed as the player does: normalized on `set`,
/// observers called after.
@MainActor
final class StubPlayer: PlayerAPI {
    /// The registrar's, set once it exists.
    var vocabulary: RecordingVocabularyRegistrar?
    private var values: [String: PropertyValue] = [:]
    private var observers: [String: [Int: @MainActor (PropertyValue?) -> Void]] = [:]
    private var nextObserver = 0

    var properties: [PropertyDescriptor] { vocabulary?.properties ?? [] }
    var commands: [CommandDescriptor] { [] }
    var bindings: [InputBinding] { [] }
    var statistics: PlayerStatistics { PlayerStatistics() }

    func value<Value>(of key: PropertyKey<Value>) -> Value {
        if let value = value(ofProperty: key.name), let typed = Value(propertyValue: value) { return typed }
        return Value.placeholder
    }

    func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError) {
        try set(property: key.name, to: value.propertyValue)
    }

    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken {
        observe(property: key.name) { [weak self] _ in
            guard let self else { return }
            handler(value(of: key))
        }
    }

    func value(ofProperty name: String) -> PropertyValue? {
        values[name] ?? properties.first { $0.name == name }?.defaultValue.propertyValue
    }

    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken {
        nextObserver += 1
        let id = nextObserver
        observers[name, default: [:]][id] = handler
        return ObserverToken { [weak self] in self?.observers[name]?[id] = nil }
    }

    func set(property name: String, to value: PropertyValue) throws(PropertyError) {
        guard let descriptor = properties.first(where: { $0.name == name }) else { throw .unknown(name) }
        guard let normalized = descriptor.normalize(propertyValue: value) else { throw .invalidValue(name) }
        values[name] = normalized
        for handler in observers[name, default: [:]].values {
            handler(normalized)
        }
    }

    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws {}
    func execute(_ command: InputCommand) async throws {}
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken { ObserverToken {} }
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail? { nil }
}
