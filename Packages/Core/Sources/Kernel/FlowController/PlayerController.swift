import FlowDiagnostics
public import FlowMedia
public import FlowPlayerAPI
import Observation
import os

/// Command / Property / Event hub implementing `PlayerAPI` (docs/architecture/player-api.md).
///
/// Registers the built-in property and command catalog; the frontend and modules add theirs through owner-scoped
/// `VocabularyRegistrar`s. The engine registers command handlers, observes writable properties, and publishes read-only
/// ones; UI and modules use it through `PlayerAPI`. For SwiftUI, read properties inside an `@Observable` view model or
/// view body; Observation tracks each property separately.
@MainActor
public final class PlayerController: PlayerBackend, SettingsSink {
    // Internal, not private: `VocabularyRegistrar` registers and revokes through them.
    let store = PropertyStore()
    var handlers: [String: @MainActor (any Sendable) async throws -> Void] = [:]
    /// Observable bindings and text-form commands.
    let catalog: InputCatalog
    /// Owners in the order they were made, which orders their default bindings.
    var registrars: [VocabularyRegistrar] = []
    /// settings.json and per-file overrides by name, all of them: a property registered later starts with its value.
    private(set) var userSettings: [String: PropertyValue] = [:]
    private(set) var fileOverrides: [String: PropertyValue] = [:]

    private var eventHandlers: [Int: @MainActor (PlayerEvent) -> Void] = [:]
    private var nextEventHandlerID = 0
    private var statisticsProvider: @MainActor () -> PlayerStatistics = { PlayerStatistics() }
    private var thumbnailProvider: (@MainActor (MediaTime, PixelSize) async throws -> VideoThumbnail?)?

    private let builtinBindings: [InputBinding]
    private var userBindings = ""
    private var nodeTypesObserver: ObserverToken?

    /// - Parameter vocabulary: The frontend's properties and default bindings, registered under the `frontend` owner.
    public init(vocabulary: FrontendVocabulary = FrontendVocabulary()) {
        let defaults = InputBinding.list(parsing: InputConf.defaults)
        assert(defaults.invalidLines.isEmpty, "Invalid default bindings on lines \(defaults.invalidLines)")
        builtinBindings = defaults.bindings
        catalog = InputCatalog(bindings: defaults.bindings, commands: CommandDescriptor.builtins)
        let nodeLists = NodeListNormalizer()
        for descriptor in PropertyDescriptor.builtins(nodeLists: nodeLists) {
            let registered = store.register(descriptor)
            precondition(registered, "Property \(descriptor.name) registered twice")
        }
        nodeTypesObserver = store.observe(.renderNodeTypes) { [store] types in
            nodeLists.update(types)
            // Entries stored before a module registered their type take its parameters now.
            store.slot(for: .renderFrameNodes)?.renormalize()
            store.slot(for: .renderDisplayNodes)?.renormalize()
        }
        // Property operations need no engine, so the controller handles them.
        register(.set) { [unowned self] in try set($0) }
        register(.add) { [unowned self] in try add($0) }
        register(.cycle) { [unowned self] in try cycle($0) }
        do {
            try vocabulary.register(in: makeRegistrar(owner: "frontend"))
        } catch {
            preconditionFailure("Invalid frontend vocabulary: \(error)")
        }
    }

    // MARK: Properties

    // Rules come from the registered descriptor, never from the caller's key (docs/properties.md#design).

    public var properties: [PropertyDescriptor] { store.descriptors }

    public func value<Value>(of key: PropertyKey<Value>) -> Value {
        guard let slot = store.slot(for: key) else {
            FlowLog.command.publish(.fault, "property \(key.name) is not of type \(Value.self)")
            // Still tracks the catalog, so a view updates if the property is registered again with this type.
            _ = store.descriptors
            return .placeholder
        }
        return slot.value
    }

    public func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError) {
        guard let storage = store.storage(named: key.name) else { throw .unknown(key.name) }
        guard !storage.descriptor.isReadOnly else { throw .readOnly(key.name) }
        guard let slot = storage as? PropertySlot<Value>, let normalized = storage.descriptor.normalize(value) else {
            throw .invalidValue(key.name)
        }
        slot.store(normalized, in: .runtime)
    }

    public func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken {
        store.observe(key, handler)
    }

    public func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken {
        store.observe(property: name, handler)
    }

    public func value(ofProperty name: String) -> PropertyValue? {
        guard let storage = store.storage(named: name) else {
            // Tracks the catalog, so a view updates once the property is registered.
            _ = store.descriptors
            return nil
        }
        return storage.propertyValue
    }

    public func set(property name: String, to value: PropertyValue) throws(PropertyError) {
        try write(value, named: name, in: .runtime)
    }

    /// Settings side: replaces the user layer (settings.json) with `values`; savable properties not in it fall back to
    /// their default. A property whose user value changes also drops its runtime value, so an edited setting applies now.
    /// Returns what it rejected: unknown, read-only, not savable, or invalid names.
    @discardableResult
    public func replaceUserSettings(_ values: [String: PropertyValue]) -> [PropertyError] {
        replace(.user, with: values)
    }

    /// Replaces the per-file overrides of the loaded file with `values`; empty clears them. Above settings, below
    /// runtime values; a property in `values` drops its runtime value, so what a file remembers wins over adjustments
    /// left from the previous file, which stay for the others. Returns the names it rejected, as `replaceUserSettings(_:)`.
    @discardableResult
    public func replaceFileOverrides(_ values: [String: PropertyValue]) -> [PropertyError] {
        replace(.file, with: values)
    }

    private func replace(_ layer: PropertyLayer, with values: [String: PropertyValue]) -> [PropertyError] {
        switch layer {
        case .user: userSettings = values
        case .file: fileOverrides = values
        case .runtime: preconditionFailure("The runtime layer is never replaced")
        }
        var rejected: [PropertyError] = []
        for name in values.keys {
            guard let storage = store.storage(named: name) else {
                rejected.append(.unknown(name))
                continue
            }
            if storage.descriptor.isReadOnly {
                rejected.append(.readOnly(name))
            } else if !storage.descriptor.isSavable {
                rejected.append(.notSavable(name))
            }
        }
        for descriptor in store.descriptors where descriptor.isSavable {
            guard let storage = store.storage(named: descriptor.name) else { continue }
            let previous = storage.propertyValue(in: layer)
            if let value = values[descriptor.name] {
                if !storage.store(value, in: layer) {
                    rejected.append(.invalidValue(descriptor.name))
                    storage.clear(layer)
                }
            } else {
                storage.clear(layer)
            }
            switch layer {
            case .user where storage.propertyValue(in: layer) != previous: storage.clear(.runtime)
            case .file where values[descriptor.name] != nil: storage.clear(.runtime)
            default: break
            }
        }
        return rejected
    }

    /// Engine side: stores a value, including read-only properties. Normalizes but never throws; does nothing for a
    /// property not registered with this value type.
    public func publish<Value>(_ key: PropertyKey<Value>, _ value: Value) {
        guard let storage = store.storage(named: key.name), let slot = storage as? PropertySlot<Value> else { return }
        slot.store(storage.descriptor.normalize(value) ?? slot.defaultValue, in: .runtime)
    }

    private func write(_ value: PropertyValue, named name: String, in layer: PropertyLayer) throws(PropertyError) {
        try update(named: name, in: layer) { _ in value }
    }

    /// Stores `transform` of the current value, normalized; throws `invalidValue` if it returns `nil` or an invalid value.
    private func update(
        named name: String,
        in layer: PropertyLayer = .runtime,
        _ transform: (any AnyPropertySlot) -> PropertyValue?
    ) throws(PropertyError) {
        guard let storage = store.storage(named: name) else { throw .unknown(name) }
        guard !storage.descriptor.isReadOnly else { throw .readOnly(name) }
        guard let value = transform(storage), storage.store(value, in: layer) else { throw .invalidValue(name) }
    }

    /// The `set` command: the text decoded by the property's type, then stored as `set(property:to:)` does.
    private func set(_ request: SetRequest) throws(PropertyError) {
        let name = request.property
        guard let descriptor = store.storage(named: name)?.descriptor else { throw .unknown(name) }
        guard !descriptor.isReadOnly else { throw .readOnly(name) }
        var type = descriptor.type
        if case .optional(let wrapped) = type {
            // mpv turns a track off with `no`; `null` as `flow --get` prints it.
            if request.text == "no" || request.text == "null" { return try set(property: name, to: .null) }
            type = wrapped
        }
        let value: PropertyValue? = switch type {
        case .bool:
            switch request.text {
            case "yes", "true": .bool(true)
            case "no", "false": .bool(false)
            default: nil
            }
        case .int: Int(request.text).map(PropertyValue.int)
        case .double, .time: Double(request.text).flatMap { $0.isFinite ? .double($0) : nil }
        case .string, .choice: .string(request.text)
        case .array, .object: throw .notText(name)
        case .error, .size, .track, .module, .nodeType, .optional: nil
        }
        guard let value else { throw .invalidValue(name) }
        try set(property: name, to: value)
    }

    /// The `add` command: integer and floating-point properties.
    private func add(_ request: AddRequest) throws(PropertyError) {
        let amount = request.amount
        try update(named: request.property) { storage in
            switch storage.propertyValue {
            case .int(let value):
                guard let amount = Int(exactly: amount) else { return nil }
                let (sum, overflow) = value.addingReportingOverflow(amount)
                return overflow ? nil : .int(sum)
            case .double(let value):
                return amount.isFinite ? .double(value + amount) : nil
            default:
                return nil
            }
        }
    }

    /// The `cycle` command: toggles a Bool, or moves to the next of a track selector's positions (off, then each track
    /// of its kind), the descriptor's `choices`, or its `steps`; all wrap around but `steps` without `wrapsSteps`.
    private func cycle(_ request: CycleRequest) throws(PropertyError) {
        let direction = request.direction
        try update(named: request.property) { storage in
            let current = storage.propertyValue
            let descriptor = storage.descriptor
            if case .bool(let value) = current { return .bool(!value) }
            if let kind = descriptor.selectedTrackKind {
                let count = value(of: .playbackTracks).count { $0.kind == kind }
                // A number beyond the tracks, still waiting for the engine to turn it off, counts as the last.
                let position = min(Int(propertyValue: current) ?? 0, count)
                let next = Self.step(after: position, in: Array(0...count), direction, wraps: true)
                return next == 0 ? .null : next.map(PropertyValue.int)
            }
            if case .string(let value) = current {
                let choices = choices(of: descriptor)
                // A value among none of them, e.g. a node id no longer registered, sits before the first.
                let index = choices.firstIndex(of: value) ?? -1
                return Self.step(after: index, in: Array(choices.indices), direction, wraps: true).map { .string(choices[$0]) }
            }
            // `.double` decodes to an integer property too, if integral.
            guard let value = Double(propertyValue: current) else { return nil }
            let steps = descriptor.steps.compactMap { Double(propertyValue: $0) }
            // A value set elsewhere may differ from a step by rounding.
            let snapped = steps.first { abs($0 - value) < 1e-6 } ?? value
            return Self.step(after: snapped, in: steps, direction, wraps: descriptor.wrapsSteps).map(PropertyValue.double)
        }
    }

    /// The first of ascending `steps` above `value` (the last below it `down`); past an end, the other end if `wraps`,
    /// else that end. `nil` without steps.
    private static func step<Step: Comparable>(after value: Step, in steps: [Step], _ direction: CycleRequest.Direction, wraps: Bool) -> Step? {
        switch direction {
        case .up: steps.first { $0 > value } ?? (wraps ? steps.first : steps.last)
        case .down: steps.last { $0 < value } ?? (wraps ? steps.last : steps.first)
        }
    }

    /// `choices`, then the ids in `choicesProperty` not among them.
    private func choices(of descriptor: PropertyDescriptor) -> [String] {
        let fixed = descriptor.choices
        guard let key = descriptor.choicesProperty else { return fixed }
        return fixed + value(of: key).filter { !fixed.contains($0) }
    }

    // MARK: Bindings

    public var bindings: [InputBinding] { catalog.bindings }

    /// Settings side: the bindings the user's input.conf goes over, the built-in defaults and each owner's in order;
    /// observable.
    public var defaultBindings: [InputBinding] { catalog.defaultBindings }

    /// Settings side: the user's input.conf on top of the defaults (docs/architecture/player-api.md#key-bindings); `""`
    /// restores the defaults. Returns the 1-based numbers of lines in `text` that do not parse; the others apply.
    @discardableResult
    public func replaceUserBindings(_ text: String) -> [Int] {
        userBindings = text
        return updateBindings()
    }

    /// The built-in defaults, each owner's in order, then the user's input.conf; returns the lines that do not parse.
    @discardableResult
    func updateBindings() -> [Int] {
        let defaults = registrars.reduce(into: builtinBindings) { defaults, registrar in
            for binding in registrar.bindings {
                defaults.bind(binding)
            }
        }
        if defaults != catalog.defaultBindings {
            catalog.defaultBindings = defaults
        }
        let user = InputBinding.list(parsing: userBindings, over: defaults)
        if user.bindings != catalog.bindings {
            catalog.bindings = user.bindings
        }
        return user.invalidLines
    }

    // MARK: Commands

    /// Engine side: installs the handler for `command`, replacing any previous one.
    public func register<Arguments>(_ command: CommandKey<Arguments>, handler: @escaping @MainActor (Arguments) async throws -> Void) {
        handlers[command.name] = Self.erase(command, handler)
    }

    public func unregister(_ command: CommandKey<some Any>) {
        handlers[command.name] = nil
    }

    static func erase<Arguments>(
        _ command: CommandKey<Arguments>,
        _ handler: @escaping @MainActor (Arguments) async throws -> Void
    ) -> @MainActor (any Sendable) async throws -> Void {
        { arguments in
            guard let typed = arguments as? Arguments else {
                preconditionFailure("Command \(command.name) called with mismatched arguments")
            }
            try await handler(typed)
        }
    }

    public func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws {
        try await run(command.name, arguments)
    }

    public var commands: [CommandDescriptor] { catalog.commands }

    public func execute(_ command: InputCommand) async throws {
        guard let descriptor = catalog.commands.first(where: { $0.name == command.name }) else {
            throw CommandError.unknownCommand(command.name)
        }
        guard let arguments = descriptor.arguments(parsing: command.arguments) else {
            throw CommandError.invalidArguments(command.description)
        }
        try await run(command.name, arguments)
    }

    private func run(_ name: String, _ arguments: any Sendable) async throws {
        guard let handler = handlers[name] else { throw CommandError.unknownCommand(name) }
        FlowLog.command.debug("execute \(name, privacy: .public)")
        try await handler(arguments)
    }

    // MARK: Statistics

    public var statistics: PlayerStatistics { statisticsProvider() }

    /// Engine side: installs what `statistics` returns, replacing any previous provider; all zero without one.
    public func provideStatistics(_ provider: @escaping @MainActor () -> PlayerStatistics) {
        statisticsProvider = provider
    }

    // MARK: Thumbnails

    public func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail? {
        try await thumbnailProvider?(time, maxSize)
    }

    /// Engine side: installs what `thumbnail(at:maxSize:)` calls; `nil` without one.
    public func provideThumbnails(_ provider: @escaping @MainActor (MediaTime, PixelSize) async throws -> VideoThumbnail?) {
        thumbnailProvider = provider
    }

    // MARK: Events

    /// Engine side: delivers `event` to every handler.
    public func emit(_ event: PlayerEvent) {
        for (_, handler) in eventHandlers.sorted(by: { $0.key < $1.key }) {
            handler(event)
        }
    }

    public func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken {
        nextEventHandlerID += 1
        let id = nextEventHandlerID
        eventHandlers[id] = handler
        return ObserverToken { [weak self] in
            self?.eventHandlers[id] = nil
        }
    }
}

/// `bindings` and `commands` observable, so menus and tooltips follow input.conf and registrations.
@MainActor
@Observable
final class InputCatalog {
    var bindings: [InputBinding]
    /// `bindings` without the user's input.conf.
    var defaultBindings: [InputBinding]
    var commands: [CommandDescriptor]

    init(bindings: [InputBinding], commands: [CommandDescriptor]) {
        self.bindings = bindings
        defaultBindings = bindings
        self.commands = commands
    }
}
