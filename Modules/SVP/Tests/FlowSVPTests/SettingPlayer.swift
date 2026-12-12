import FlowMedia
import FlowPlayerAPI

/// A player that only keeps property values, set by tests, and tells their observers: the module reads
/// `render.node-types` from it, the mpv IPC socket the playback properties, statistics, and events.
@MainActor
final class SettingPlayer: PlayerAPI {
    private var values: [String: PropertyValue] = [:]
    private var observers: [String: [@MainActor (PropertyValue) -> Void]] = [:]
    private var eventHandlers: [@MainActor (PlayerEvent) -> Void] = []
    var statistics = PlayerStatistics()

    func send(_ event: PlayerEvent) {
        for handler in eventHandlers {
            handler(event)
        }
    }

    func value<Value>(of key: PropertyKey<Value>) -> Value {
        values[key.name].flatMap(Value.init(propertyValue:)) ?? Value.placeholder
    }

    func set<Value>(_ key: PropertyKey<Value>, to value: Value) {
        values[key.name] = value.propertyValue
        for observer in observers[key.name] ?? [] {
            observer(value.propertyValue)
        }
    }

    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken {
        observers[key.name, default: []].append { value in
            if let value = Value(propertyValue: value) { handler(value) }
        }
        return ObserverToken {}
    }

    var properties: [PropertyDescriptor] { unused() }
    var commands: [CommandDescriptor] { unused() }
    var bindings: [InputBinding] { unused() }
    func value(ofProperty name: String) -> PropertyValue? { unused() }
    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken { unused() }
    func set(property name: String, to value: PropertyValue) throws(PropertyError) { unused() }
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws { unused() }
    func execute(_ command: InputCommand) async throws { unused() }
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken {
        eventHandlers.append(handler)
        return ObserverToken {}
    }
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail? { unused() }

    private func unused() -> Never {
        preconditionFailure("SettingPlayer keeps only property values")
    }
}
