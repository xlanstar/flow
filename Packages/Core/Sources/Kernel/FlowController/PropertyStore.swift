import FlowPlayerAPI
import Observation

/// Properties with Observation tracking and change callbacks, registered and revoked at runtime.
///
/// A slot outlives its registration: typed reads and observers made before a property is registered, or kept after its
/// owner is revoked, see it again once it is registered with the same value type.
@MainActor
final class PropertyStore {
    private let catalog = PropertyCatalog()
    private var slots: [String: any AnyPropertySlot] = [:]
    /// `observe(property:_:)` handlers by name; they outlive slots replaced by another value type.
    private var namedObservers: [String: [Int: @MainActor (PropertyValue?) -> Void]] = [:]
    private var nextObserverID = 0

    /// Registered properties in registration order; observable.
    var descriptors: [PropertyDescriptor] { catalog.descriptors }

    /// `false` if a property of the name is registered.
    func register(_ descriptor: PropertyDescriptor) -> Bool {
        guard storage(named: descriptor.name) == nil else { return false }
        attach(descriptor, defaultValue: descriptor.defaultValue)
        catalog.descriptors.append(descriptor)
        return true
    }

    /// Back to unregistered: drops every layer and shows the placeholder.
    func unregister(_ name: String) {
        guard let index = catalog.descriptors.firstIndex(where: { $0.name == name }) else { return }
        catalog.descriptors.remove(at: index)
        slots[name]?.detach()
    }

    /// The slot typed reads and observers use, made unregistered on first use; `nil` if it holds another value type.
    func slot<Value>(for key: PropertyKey<Value>) -> PropertySlot<Value>? {
        if let existing = slots[key.name] { return existing as? PropertySlot<Value> }
        let slot = makeSlot(PropertySlot<Value>.self, named: key.name)
        slots[key.name] = slot
        return slot
    }

    /// The registered property of the name.
    func storage(named name: String) -> (any AnyPropertySlot)? {
        guard let slot = slots[name], slot.isRegistered else { return nil }
        return slot
    }

    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken {
        guard let slot = slot(for: key) else { return ObserverToken {} }
        nextObserverID += 1
        let id = nextObserverID
        slot.observers[id] = handler
        return ObserverToken { [weak slot] in
            slot?.observers[id] = nil
        }
    }

    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken {
        nextObserverID += 1
        let id = nextObserverID
        namedObservers[name, default: [:]][id] = handler
        return ObserverToken { [weak self] in
            self?.namedObservers[name]?[id] = nil
        }
    }

    private func attach<Value: PropertyValueConvertible>(_ descriptor: PropertyDescriptor, defaultValue: Value) {
        // A slot of another value type is replaced, with its typed observers: they expect values the property cannot
        // hold. Named ones stay.
        let slot = slots[descriptor.name] as? PropertySlot<Value> ?? makeSlot(PropertySlot<Value>.self, named: descriptor.name)
        slots[descriptor.name] = slot
        slot.attach(descriptor, defaultValue: defaultValue)
    }

    private func makeSlot<Value>(_: PropertySlot<Value>.Type, named name: String) -> PropertySlot<Value> {
        let slot = PropertySlot<Value>()
        slot.onChange = { [weak self, weak slot] in
            guard let self, let observers = namedObservers[name], !observers.isEmpty else { return }
            let value = slot?.isRegistered == true ? slot?.propertyValue : nil
            // Registration order, as typed observers.
            for (_, handler) in observers.sorted(by: { $0.key < $1.key }) {
                handler(value)
            }
        }
        return slot
    }
}

/// `properties` observable, so settings and MCP follow registrations.
@MainActor
@Observable
private final class PropertyCatalog {
    var descriptors: [PropertyDescriptor] = []
}

/// Where a value comes from; the effective value is that of the highest layer set, else the descriptor's default
/// (docs/architecture/player-api.md#commands-and-properties).
// Separate layers let settings and per-file overrides change without discarding what was set at runtime.
enum PropertyLayer: CaseIterable {
    /// settings.json; savable properties only.
    case user
    /// Per-file overrides of the loaded file; savable properties only.
    case file
    /// `set` and engine publishes.
    case runtime
}

/// A slot addressed by name.
@MainActor
protocol AnyPropertySlot: AnyObject {
    /// `nil` while unregistered.
    var registration: PropertyDescriptor? { get }
    var propertyValue: PropertyValue { get }
    /// The value `layer` holds, `nil` if unset.
    func propertyValue(in layer: PropertyLayer) -> PropertyValue?
    /// Decodes and normalizes `value`; `false` if invalid or unregistered.
    func store(_ value: PropertyValue, in layer: PropertyLayer) -> Bool
    func clear(_ layer: PropertyLayer)
    func detach()
}

extension AnyPropertySlot {
    var isRegistered: Bool { registration != nil }

    /// Only for slots from `PropertyStore.storage(named:)`, which are registered.
    var descriptor: PropertyDescriptor {
        guard let registration else { preconditionFailure("Property slot is not registered") }
        return registration
    }
}

/// One observable property; SwiftUI views reading `value` re-render only when this property changes.
@MainActor
@Observable
final class PropertySlot<Value: PropertyValueConvertible>: AnyPropertySlot {
    private(set) var value: Value = .placeholder
    @ObservationIgnored private(set) var registration: PropertyDescriptor?
    /// The descriptor's default; the placeholder while unregistered.
    @ObservationIgnored private(set) var defaultValue: Value = .placeholder
    @ObservationIgnored private var userValue: Value?
    @ObservationIgnored private var fileValue: Value?
    @ObservationIgnored private var runtimeValue: Value?
    @ObservationIgnored var observers: [Int: @MainActor (Value) -> Void] = [:]
    /// After `observers`, for `PropertyStore.observe(property:_:)`.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?

    var propertyValue: PropertyValue { value.propertyValue }

    func attach(_ descriptor: PropertyDescriptor, defaultValue: Value) {
        registration = descriptor
        self.defaultValue = defaultValue
        update()
    }

    func detach() {
        registration = nil
        defaultValue = .placeholder
        userValue = nil
        fileValue = nil
        runtimeValue = nil
        update()
    }

    func propertyValue(in layer: PropertyLayer) -> PropertyValue? {
        self[layer]?.propertyValue
    }

    /// Stores an already normalized value and notifies observers if the effective value changed.
    func store(_ newValue: Value, in layer: PropertyLayer) {
        self[layer] = newValue
        update()
    }

    func store(_ value: PropertyValue, in layer: PropertyLayer) -> Bool {
        guard let registration, let typed = Value(propertyValue: value), let normalized = registration.normalize(typed) else { return false }
        store(normalized, in: layer)
        return true
    }

    /// Normalizes each layer's value again, as when it was stored, after what the descriptor's normalization reads
    /// changed; keeps a value it would now reject.
    func renormalize() {
        guard let registration else { return }
        for layer in PropertyLayer.allCases {
            if let value = self[layer], let normalized = registration.normalize(value) { self[layer] = normalized }
        }
        update()
    }

    func clear(_ layer: PropertyLayer) {
        guard self[layer] != nil else { return }
        self[layer] = nil
        update()
    }

    private subscript(layer: PropertyLayer) -> Value? {
        get {
            switch layer {
            case .user: userValue
            case .file: fileValue
            case .runtime: runtimeValue
            }
        }
        set {
            switch layer {
            case .user: userValue = newValue
            case .file: fileValue = newValue
            case .runtime: runtimeValue = newValue
            }
        }
    }

    private func update() {
        let newValue = runtimeValue ?? fileValue ?? userValue ?? defaultValue
        guard value != newValue else { return }
        value = newValue
        // Snapshot in registration order: handlers may add or cancel observers.
        for (_, handler) in observers.sorted(by: { $0.key < $1.key }) {
            handler(newValue)
        }
        onChange?()
    }
}
