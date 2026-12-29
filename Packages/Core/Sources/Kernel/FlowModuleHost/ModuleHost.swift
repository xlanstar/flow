public import FlowComponents
import FlowDiagnostics
public import FlowModuleAPI
public import FlowPlayerAPI
import os

/// One module in the app's composition root (docs/architecture/modules.md#module-model). Order sets component preference.
public struct ModuleEntry: Sendable {
    /// Ids with it are first-party; `ModuleHost` rejects it on others.
    public static let firstPartyPrefix = "dev.lanstar.flow."

    public let id: String
    /// Display name.
    public let name: String
    /// An external module's SemVer, which `Status` shows.
    public let version: String?
    /// Where an external module came from, which `Status` shows.
    public let source: String?
    /// Built with the app; an external module may not take a `firstPartyPrefix` id.
    public let isFirstParty: Bool
    public let make: @MainActor @Sendable () -> any FlowModule
    /// `ModuleHost` runs it once the module is retired (`retire(_:)`) and inactive; never at shutdown.
    public let retire: (@MainActor @Sendable () -> Void)?

    public init(_ type: any FlowModule.Type) {
        self.init(id: type.id, name: type.name) { type.init() }
    }

    /// For a module built from runtime data the closure captures, e.g. an external one. `make` cannot throw: load
    /// beforehand and let `activate` throw, which `ModuleHost` keeps in `Status.failure`.
    public init(
        id: String,
        name: String,
        version: String? = nil,
        source: String? = nil,
        isFirstParty: Bool = true,
        make: @escaping @MainActor @Sendable () -> any FlowModule,
        retire: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.source = source
        self.isFirstParty = isFirstParty
        self.make = make
        self.retire = retire
    }

    fileprivate var hasReservedID: Bool {
        !isFirstParty && id.hasPrefix(Self.firstPartyPrefix)
    }
}

public enum ModuleHostError: Error, Sendable, Equatable {
    case unknownModule(String)
    /// The module threw from `activate`.
    case activationFailed(String, message: String)
    /// Deactivating the module would leave these required kinds without a component.
    case wouldLeaveMissing([ComponentKind])
    /// After activation nothing provides these required kinds; `failures` lists `"id: reason"` of each module that failed.
    case missingComponents([ComponentKind], failures: [String])
    /// `add(_:at:)`: a module with the id is already there, also one retired.
    case duplicateModule(String)
    /// `add(_:at:)`: an external module took an id with `ModuleEntry.firstPartyPrefix`.
    case reservedID(String)
    /// `setEnabled(true, module:)`: the module was retired and is gone at the next launch.
    case retired(String)
    /// `retire(_:)`: a first-party module ships with the app, so it is never uninstalled.
    case firstParty(String)
}

/// Makes one module's `ModuleContext.vocabulary` for an activation; ties revoking it to `registrar` with
/// `ComponentRegistrar.onRevoke`.
public typealias VocabularyProvider = @MainActor (ComponentRegistrar) -> any VocabularyRegistry

/// Makes a registry for one module's `ModuleContext.registry(_:)`, e.g. its views; ties revoking it to `registrar` with
/// `ComponentRegistrar.onRevoke`.
public typealias RegistryProvider = @MainActor (ComponentRegistrar) -> Any

/// Activates, deactivates, and revokes modules, and keeps which ones are disabled
/// (docs/architecture/modules.md#enabling-and-disabling). Modules are added at launch or later (`add(_:at:)`), never removed: a
/// loaded image cannot be unloaded safely, so a module uninstalled or upgraded is retired until the next launch.
@MainActor
public final class ModuleHost {
    public struct Status: Sendable, Hashable {
        public var id: String
        public var name: String
        public var version: String?
        public var source: String?
        public var isActive: Bool
        /// Disabled by `init(disabled:)`, `setEnabled(false, module:)`, or `setDisabled(_:)`; still active while it is the
        /// only provider of a required kind (`onlyProviderOf`), deactivated once another module provides it.
        public var isDisabled: Bool
        /// `retire(_:)`: deactivated for good once no required kind needs it (`onlyProviderOf`); the change completes at
        /// the next launch.
        public var isRetired: Bool
        /// Why the last activation threw; `nil` once it succeeds.
        public var failure: String?
        /// Required kinds no other active module provides, so deactivating it would leave them missing.
        public var onlyProviderOf: [ComponentKind]
    }

    private struct Slot {
        var entry: ModuleEntry
        var owner: RegistrationOwner
        var instance: (any FlowModule)?
        var failure: String?
        var isRetired = false
        /// `entry.retire` ran.
        var isRetirementComplete = false
    }

    private let store: ComponentStore
    private let player: any PlayerAPI
    private let vocabulary: VocabularyProvider
    private let required: [ComponentKind]
    private let registries: [RegistryProvider]
    /// In `store.owners` order.
    private var slots: [Slot]
    /// Also ids of modules not added yet.
    private var disabled: Set<String>

    /// - Parameters:
    ///   - entries: The app's modules, in preference order; ids must be unique, and only first-party ones may have
    ///     `ModuleEntry.firstPartyPrefix`.
    ///   - required: Kinds `setEnabled(false, module:)` must not leave without a component.
    ///   - registries: What each module's `ModuleContext.registry(_:)` finds, made per activation.
    ///   - disabled: Ids `activateAll()` and `add(_:at:)` leave inactive, without making them, unless needed for
    ///     `required`.
    public init(
        entries: [ModuleEntry],
        store: ComponentStore,
        player: any PlayerAPI,
        vocabulary: @escaping VocabularyProvider,
        required: [ComponentKind] = ComponentKind.required,
        registries: [RegistryProvider] = [],
        disabled: Set<String> = []
    ) {
        precondition(Set(entries.map(\.id)).count == entries.count, "Duplicate module ids")
        precondition(!entries.contains(where: \.hasReservedID), "External module with a first-party id")
        self.store = store
        self.player = player
        self.vocabulary = vocabulary
        self.required = required
        self.registries = registries
        self.disabled = disabled
        slots = entries.map { entry in
            let owner = RegistrationOwner(id: entry.id)
            store.add(owner)
            return Slot(entry: entry, owner: owner, instance: nil)
        }
    }

    /// In preference order; computed on each read, so `onlyProviderOf` follows every change.
    public var modules: [Status] {
        let missing = store.missing(required)
        return slots.map { slot in
            Status(
                id: slot.entry.id,
                name: slot.entry.name,
                version: slot.entry.version,
                source: slot.entry.source,
                isActive: slot.instance != nil,
                isDisabled: disabled.contains(slot.entry.id),
                isRetired: slot.isRetired,
                failure: slot.failure,
                onlyProviderOf: slot.instance == nil ? [] : lost(deactivating: slot, missing: missing)
            )
        }
    }

    /// Activates every inactive module that is neither disabled nor retired, in order, first-party ones first. A module
    /// that throws is logged, left inactive, and its reason kept in `Status.failure`. Then, while a required kind has no
    /// component, activates disabled modules the same way, keeping only those that provide one. Whether enough remain is
    /// the caller's check (`ComponentStore.missing`).
    public func activateAll() {
        // First-party first: an external module cannot take a runtime id first, and one disabled, e.g. after it crashed
        // Flow, is loaded only if no built-in module provides the missing kind.
        for isFirstParty in [true, false] {
            for index in slots.indices where slots[index].entry.isFirstParty == isFirstParty && slots[index].instance == nil
                && isWanted(slots[index]) {
                tryActivate(at: index)
            }
        }
        var missing = store.missing(required)
        for isFirstParty in [true, false] {
            for index in slots.indices where !missing.isEmpty && slots[index].entry.isFirstParty == isFirstParty
                && disabled.contains(slots[index].entry.id) {
                guard slots[index].instance == nil, !slots[index].isRetired, tryActivate(at: index) else { continue }
                let remaining = store.missing(required)
                if remaining.count < missing.count {
                    missing = remaining
                    FlowLog.modules.publish(.default, "module \(self.slots[index].entry.id) is disabled but provides a required kind")
                } else {
                    deactivate(at: index)
                }
            }
        }
        deactivateRedundant()
    }

    /// Adds a module at `position` in the preference order, e.g. one installed while running, and activates it unless
    /// disabled; an activation that throws is logged and kept in `Status.failure`. A module disabled or retired but kept
    /// for a required kind (`Status.onlyProviderOf`) goes once the new one provides it. With `activate` false, it waits
    /// for `activateAll()`, which can also start it disabled for a missing required kind, e.g. an external module at
    /// launch.
    /// - Throws: `.duplicateModule` for an id already added, `.reservedID` for an external module with a first-party id,
    ///   `.unknownModule` if `position` names a module not added.
    public func add(_ entry: ModuleEntry, at position: ComponentStore.Position = .last, activate: Bool = true) throws(ModuleHostError) {
        guard !slots.contains(where: { $0.entry.id == entry.id }) else { throw .duplicateModule(entry.id) }
        guard !entry.hasReservedID else { throw .reservedID(entry.id) }
        switch position {
        case .before(let reference), .after(let reference):
            guard store.owners.contains(reference) else { throw .unknownModule(reference.id) }
        case .first, .last:
            break
        }
        let owner = RegistrationOwner(id: entry.id)
        store.add(owner, at: position)
        slots.append(Slot(entry: entry, owner: owner, instance: nil))
        let owners = store.owners
        slots.sort { (owners.firstIndex(of: $0.owner) ?? owners.count) < (owners.firstIndex(of: $1.owner) ?? owners.count) }
        guard activate, let index = slots.firstIndex(where: { $0.entry.id == entry.id }), isWanted(slots[index]) else { return }
        if tryActivate(at: index) { deactivateRedundant() }
    }

    /// Enables or disables a module by id. Disabling revokes all its registrations.
    /// - Throws: `.wouldLeaveMissing` if the module is the only provider of a required kind: it stays active, still
    ///   marked disabled, until another module provides the kind. `.activationFailed` if enabling it throws, `.retired`
    ///   if it was retired.
    public func setEnabled(_ enabled: Bool, module id: String) throws(ModuleHostError) {
        guard let index = slots.firstIndex(where: { $0.entry.id == id }) else { throw .unknownModule(id) }
        if enabled {
            disabled.remove(id)
            try enable(at: index)
            deactivateRedundant()
        } else {
            disabled.insert(id)
            try deactivateUnlessNeeded(at: index)
        }
    }

    /// Disables exactly the modules in `ids`, also ones `add(_:at:)` adds later, and enables the others, as
    /// `setEnabled(_:module:)` does but enabling first, so the result does not depend on order; returns the errors of
    /// those it could not change.
    public func setDisabled(_ ids: Set<String>) -> [ModuleHostError] {
        let previous = disabled
        disabled = ids
        var errors: [ModuleHostError] = []
        for index in slots.indices where previous.contains(slots[index].entry.id) && !ids.contains(slots[index].entry.id) {
            do {
                try enable(at: index)
            } catch {
                errors.append(error)
            }
        }
        deactivateRedundant()
        let missing = store.missing(required)
        for slot in slots where isKept(slot) && ids.contains(slot.entry.id) && !previous.contains(slot.entry.id) {
            errors.append(.wouldLeaveMissing(lost(deactivating: slot, missing: missing)))
        }
        return errors
    }

    /// The module was uninstalled or replaced by a newer version: deactivates it for good, so the next launch, which no
    /// longer finds it or loads the new version, completes the change. Its slot stays. `ModuleEntry.retire` runs once it
    /// is inactive, now or when another module provides what it was kept for.
    /// - Throws: `.unknownModule`, `.firstParty`, or `.wouldLeaveMissing` if it is the only provider of a required
    ///   kind: it stays active until another module provides the kind.
    public func retire(_ id: String) throws(ModuleHostError) {
        guard let index = slots.firstIndex(where: { $0.entry.id == id }) else { throw .unknownModule(id) }
        guard !slots[index].entry.isFirstParty else { throw .firstParty(id) }
        slots[index].isRetired = true
        try deactivateUnlessNeeded(at: index)
    }

    /// Deactivates every module, last first.
    public func deactivateAll() {
        for index in slots.indices.reversed() {
            deactivate(at: index)
        }
    }

    /// Required kinds only `slot` provides, given the kinds `missing` already.
    private func lost(deactivating slot: Slot, missing: [ComponentKind]) -> [ComponentKind] {
        store.missing(required, excluding: slot.owner).filter { !missing.contains($0) }
    }

    private func isWanted(_ slot: Slot) -> Bool {
        !slot.isRetired && !disabled.contains(slot.entry.id)
    }

    /// Disabled or retired but still active, as the only provider of a required kind.
    private func isKept(_ slot: Slot) -> Bool {
        slot.instance != nil && !isWanted(slot)
    }

    /// Activates a module enabled again, unless active or retired.
    private func enable(at index: Int) throws(ModuleHostError) {
        guard slots[index].instance == nil else { return }
        let id = slots[index].entry.id
        guard !slots[index].isRetired else { throw .retired(id) }
        do {
            try activate(at: index)
        } catch {
            throw .activationFailed(id, message: String(describing: error))
        }
    }

    /// Deactivates each kept module (`isKept`) that another module now provides for, last first, so of several kept
    /// providers of a kind the preferred one stays. Call after activating modules: only that adds providers.
    private func deactivateRedundant() {
        for index in slots.indices.reversed() where isKept(slots[index]) {
            try? deactivateUnlessNeeded(at: index)
        }
    }

    /// Completes retiring a module, which `deactivateAll()` never does: shutting down retires nothing.
    private func deactivateUnlessNeeded(at index: Int) throws(ModuleHostError) {
        if slots[index].instance != nil {
            let lost = lost(deactivating: slots[index], missing: store.missing(required))
            guard lost.isEmpty else { throw .wouldLeaveMissing(lost) }
            deactivate(at: index)
        }
        guard slots[index].isRetired, !slots[index].isRetirementComplete else { return }
        slots[index].isRetirementComplete = true
        slots[index].entry.retire?()
    }

    /// `false` if it threw, which is logged.
    @discardableResult
    private func tryActivate(at index: Int) -> Bool {
        do {
            try activate(at: index)
            return true
        } catch {
            FlowLog.modules.failure(.error, "module \(slots[index].entry.id) failed", error)
            return false
        }
    }

    private func activate(at index: Int) throws {
        let slot = slots[index]
        let instance = slot.entry.make()
        let registrar = store.makeRegistrar(owner: slot.owner)
        let context = ModuleContext(
            components: registrar,
            vocabulary: vocabulary(registrar),
            player: player,
            registries: registries.map { $0(registrar) }
        )
        let signpost = FlowSignpost.beginControl(FlowSignpost.activate, slot.entry.id)
        defer { FlowSignpost.endControl(FlowSignpost.activate, signpost) }
        do {
            try instance.activate(context)
        } catch {
            // A partial activation must not leave registrations behind, here or in the other registries.
            store.removeAll(ownedBy: slot.owner)
            slots[index].failure = String(describing: error)
            throw error
        }
        slots[index].instance = instance
        slots[index].failure = nil
    }

    private func deactivate(at index: Int) {
        guard let instance = slots[index].instance else { return }
        instance.deactivate()
        // Also revokes the context the module may have kept.
        store.removeAll(ownedBy: slots[index].owner)
        slots[index].instance = nil
    }
}
