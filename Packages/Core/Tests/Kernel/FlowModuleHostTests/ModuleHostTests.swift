import FlowComponents
import FlowController
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import Foundation
import Testing

private struct StubDemuxerFactory: DemuxerFactory {
    let id: String
    func probe(_ source: any MediaSource) -> ProbeScore { .unsupported }
    func make(_ source: any MediaSource, opener: any MediaOpener) throws -> any Demuxer {
        throw CocoaError(.featureUnsupported)
    }
}

private final class StubRuntime: DisplayRuntime {
    let id = RuntimeID("stub")
    let acceptedPixelFormats: Set<VideoPixelFormat> = []
    let supportedSteps: Set<DisplayStep.Kind> = []
    let maxFramesInFlight = 1
    func accepts(_ presenter: any Presenter) -> Acceptance { .rejected(reason: "stub") }
    func connect(_ presenter: any Presenter) throws -> any DisplayConnection {
        throw CocoaError(.featureUnsupported)
    }
}

private final class StubImageRuntime: ImageRuntime {
    let id = RuntimeID("image")
    let acceptedPixelFormats: Set<VideoPixelFormat> = []
    func makeImageRenderer() throws -> any ImageRenderer { throw CocoaError(.featureUnsupported) }
}

private final class StubNode: ShaderNode {
    let descriptor: NodeDescriptor
    let runtime = RuntimeID("stub")
    init(_ id: String) { descriptor = NodeDescriptor(id: id, placement: .display(.main)) }
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures { NodeTextures(output: input) }
    func setQuality(_ level: Int) {}
}

private final class AlphaModule: FlowModule {
    static let id = "test.alpha"
    static let name = "Alpha"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: "alpha"))
        try context.components.register(StubRuntime())
        try context.components.register(StubNode("alpha"))
    }
    func deactivate() {}
}

private final class BetaModule: FlowModule {
    static let id = "test.beta"
    static let name = "Beta"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: "beta"))
        try context.components.register(StubNode("beta"))
    }
    func deactivate() {}
}

private struct ActivationError: Error {}

/// Keeps its context past deactivation and registers player vocabulary.
private final class KeepingModule: FlowModule {
    static let id = "test.keeping"
    static let name = "Keeping"
    static let property = PropertyKey<Int>("keeping.level")
    static let command = CommandKey<Void>("keeping.reset")
    var context: ModuleContext?
    init() {}
    func activate(_ context: ModuleContext) throws {
        self.context = context
        try context.components.register(StubDemuxerFactory(id: "keeping"))
        let vocabulary = context.vocabulary
        try vocabulary.register(PropertyDescriptor(Self.property, default: 1, readOnly: true, summary: "Level."))
        try vocabulary.register(Self.command, summary: "Resets.") {}
        try vocabulary.bind(InputBinding(KeyChord("k"), InputCommand(Self.command.name)))
        vocabulary.publish(Self.property, 2)
    }
    func deactivate() {}
}

/// Registers a runtime whose id another module already took.
private final class DuplicateRuntimeModule: FlowModule {
    static let id = "test.duplicateruntime"
    static let name = "DuplicateRuntime"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: "duplicate"))
        try context.components.register(StubRuntime())
    }
    func deactivate() {}
}

private final class BrokenModule: FlowModule {
    static let id = "test.broken"
    static let name = "Broken"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: "broken"))
        throw ActivationError()
    }
    func deactivate() {}
}

/// A registry no host here provides.
@MainActor
private protocol UnprovidedRegistry {}

/// Asks for `UnprovidedRegistry`.
private final class UnprovidedModule: FlowModule {
    static let id = "test.unprovided"
    static let name = "Unprovided"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: "unprovided"))
        _ = try context.registry((any UnprovidedRegistry).self)
    }
    func deactivate() {}
}

/// Registers the runtime `AlphaModule` does.
private final class RuntimeModule: FlowModule {
    static let id = "test.runtime"
    static let name = "Runtime"
    init() {}
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubRuntime())
    }
    func deactivate() {}
}

/// Built from runtime data, like a loaded external module.
private final class CapturedModule: FlowModule {
    static let id = "test.captured"
    static let name = "Captured"
    let demuxer: String?
    init() { demuxer = nil }
    init(demuxer: String?) { self.demuxer = demuxer }
    func activate(_ context: ModuleContext) throws {
        guard let demuxer else { throw ActivationError() }
        try context.components.register(StubDemuxerFactory(id: demuxer))
    }
    func deactivate() {}
}

extension ModuleHost {
    /// As `FlowPlayer` wires it: each module's vocabulary is revoked with its components.
    convenience init(
        entries: [ModuleEntry],
        store: ComponentStore,
        player: PlayerController,
        required: [ComponentKind] = ComponentKind.required,
        disabled: Set<String> = []
    ) {
        self.init(entries: entries, store: store, player: player, vocabulary: { registrar in
            let vocabulary = player.makeRegistrar(owner: registrar.owner.id)
            registrar.onRevoke(vocabulary.revoke)
            return vocabulary
        }, required: required, disabled: disabled)
    }
}

@MainActor
private final class Made {
    var total = 0
}

/// Deactivations and retirements, in order.
@MainActor
private final class Lifecycle {
    var events: [String] = []
}

/// Provides a demuxer and records its deactivation.
private final class RecordingModule: FlowModule {
    static let id = "test.recording"
    static let name = "Recording"
    let demuxer: String
    let lifecycle: Lifecycle?
    init() {
        demuxer = "recording"
        lifecycle = nil
    }
    init(_ demuxer: String, lifecycle: Lifecycle) {
        self.demuxer = demuxer
        self.lifecycle = lifecycle
    }
    func activate(_ context: ModuleContext) throws {
        try context.components.register(StubDemuxerFactory(id: demuxer))
    }
    func deactivate() { lifecycle?.events.append("deactivate \(demuxer)") }
}

@MainActor
struct ModuleHostTests {
    let store = ComponentStore()
    let player = PlayerController()

    @Test func registrationsFollowModuleOrder() throws {
        // Beta is activated first but listed second; preference follows the list (docs/architecture/engine.md#decoding).
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)], store: store, player: player)
        try host.setEnabled(true, module: BetaModule.id)
        host.activateAll()
        #expect(store.demuxerFactories.map(\.id) == ["alpha", "beta"])
        #expect(store.displayRuntimes.map(\.id) == [RuntimeID("stub")])
        // swiftformat:disable:next preferKeyPath - #expect treats the key path call as throwing.
        #expect(host.modules.allSatisfy { $0.isActive })
    }

    @Test func deactivatingRevokesOnlyThatModule() throws {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)], store: store, player: player)
        host.activateAll()
        try host.setEnabled(false, module: BetaModule.id)
        #expect(store.demuxerFactories.map(\.id) == ["alpha"])
        #expect(store.renderNodes.map(\.descriptor.id) == ["alpha"])
        try host.setEnabled(true, module: BetaModule.id)
        #expect(store.demuxerFactories.map(\.id) == ["alpha", "beta"])
        #expect(store.renderNodes.map(\.descriptor.id) == ["alpha", "beta"])
    }

    @Test func ownerPositionsSetPreference() throws {
        let one = RegistrationOwner(id: "one"), two = RegistrationOwner(id: "two")
        let three = RegistrationOwner(id: "three"), four = RegistrationOwner(id: "four")
        // Registered before its owner is listed: ranks after listed owners until added.
        try store.makeRegistrar(owner: four).register(StubDemuxerFactory(id: "four"))
        store.add(two)
        store.add(one, at: .first)
        store.add(three, at: .after(one))
        for owner in [one, two, three] { try store.makeRegistrar(owner: owner).register(StubDemuxerFactory(id: owner.id)) }
        #expect(store.owners == [one, three, two])
        #expect(store.demuxerFactories.map(\.id) == ["one", "three", "two", "four"])

        let revision = store.revision
        store.add(four, at: .before(three))
        store.setOrder([two, four, one, three])
        store.remove(three)
        #expect(store.revision == revision + 3)
        #expect(store.demuxerFactories.map(\.id) == ["two", "four", "one", "three"])

        // Revoking keeps the place, so re-registering ranks where it did.
        store.removeAll(ownedBy: two)
        #expect(store.owners == [two, four, one])
        try store.makeRegistrar(owner: two).register(StubDemuxerFactory(id: "two"))
        #expect(store.demuxerFactories.map(\.id) == ["two", "four", "one", "three"])
    }

    @Test func missingListsKindsNothingProvides() throws {
        let alpha = RegistrationOwner(id: "alpha"), beta = RegistrationOwner(id: "beta")
        let kinds: [ComponentKind] = [.demuxer, .displayRuntime, .imageRenderer, .presenter]
        #expect(store.missing(kinds) == kinds)
        try store.makeRegistrar(owner: alpha).register(StubDemuxerFactory(id: "alpha"))
        try store.makeRegistrar(owner: alpha).register(StubRuntime())
        try store.makeRegistrar(owner: beta).register(StubDemuxerFactory(id: "beta"))
        try store.makeRegistrar(owner: beta).register(StubImageRuntime())
        #expect(store.missing(kinds) == [.presenter])
        // An image runtime is no display runtime, and the other way round.
        #expect(store.missing(kinds, excluding: alpha) == [.displayRuntime, .presenter])
        #expect(store.missing(kinds, excluding: beta) == [.imageRenderer, .presenter])
        #expect(store.missing(ComponentKind.required) == [.mediaSource, .videoDecoder, .presenter])
    }

    @Test func deactivatingTheOnlyProviderOfARequiredKindThrows() throws {
        let host = ModuleHost(
            entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)],
            store: store,
            player: player,
            required: [.demuxer, .displayRuntime]
        )
        host.activateAll()
        #expect(throws: ModuleHostError.wouldLeaveMissing([.displayRuntime])) { try host.setEnabled(false, module: AlphaModule.id) }
        #expect(host.modules.map(\.isActive) == [true, true])
        try host.setEnabled(false, module: BetaModule.id)
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer, .displayRuntime])) {
            try host.setEnabled(false, module: AlphaModule.id)
        }
        #expect(throws: ModuleHostError.unknownModule("missing")) { try host.setEnabled(false, module: "missing") }
    }

    /// A module disabled from the start is never made, unless nothing else provides a required kind.
    @Test func disabledModulesAreNotMade() {
        let made = Made()
        let host = ModuleHost(
            entries: [ModuleEntry(AlphaModule.self), ModuleEntry(id: "beta", name: "Beta") { made.total += 1; return BetaModule() }],
            store: store,
            player: player,
            required: [],
            disabled: ["beta"]
        )
        host.activateAll()
        #expect(made.total == 0)
        #expect(host.modules.map(\.isActive) == [true, false])
        #expect(host.modules.map(\.isDisabled) == [false, true])
    }

    /// Disabled modules start in order while a required kind is missing; only one that provides it stays active.
    @Test func disabledOnlyProviderStartsAnyway() {
        let host = ModuleHost(
            entries: [ModuleEntry(BetaModule.self), ModuleEntry(AlphaModule.self)],
            store: store,
            player: player,
            required: [.displayRuntime],
            disabled: [BetaModule.id, AlphaModule.id]
        )
        host.activateAll()
        #expect(host.modules.map(\.isActive) == [false, true])
        #expect(host.modules.map(\.isDisabled) == [true, true])
        #expect(host.modules.map(\.onlyProviderOf) == [[], [.displayRuntime]])
        #expect(store.missing([.displayRuntime]).isEmpty)
    }

    /// Disabling the only provider keeps it active but marked disabled; enabling it again clears the mark.
    @Test func disablingTheOnlyProviderKeepsTheIntent() throws {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [.displayRuntime])
        host.activateAll()
        #expect(throws: ModuleHostError.wouldLeaveMissing([.displayRuntime])) { try host.setEnabled(false, module: AlphaModule.id) }
        let status = try #require(host.modules.first)
        #expect(status.isActive && status.isDisabled && status.onlyProviderOf == [.displayRuntime])
        try host.setEnabled(true, module: AlphaModule.id)
        #expect(host.modules.first?.isDisabled == false)
    }

    /// Alpha and Beta both provide the one required kind, the demuxer.
    func demuxerHost(disabled: Set<String>) -> ModuleHost {
        let host = ModuleHost(
            entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)],
            store: store,
            player: player,
            required: [.demuxer],
            disabled: disabled
        )
        host.activateAll()
        return host
    }

    /// One change that swaps the disabled provider: enabling goes first, so either way exactly the enabled one is active.
    @Test func swappingProvidersInOneChange() {
        let host = demuxerHost(disabled: [BetaModule.id])
        #expect(host.setDisabled([AlphaModule.id]).isEmpty)
        #expect(host.modules.map(\.isActive) == [false, true])
        #expect(host.setDisabled([BetaModule.id]).isEmpty)
        #expect(host.modules.map(\.isActive) == [true, false])
    }

    /// A disabled module kept as the only provider goes once another module provides the kind.
    @Test func keptProviderGoesOnceAnotherProvides() throws {
        let host = demuxerHost(disabled: [BetaModule.id])
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer])) { try host.setEnabled(false, module: AlphaModule.id) }
        try host.setEnabled(true, module: BetaModule.id)
        #expect(host.modules.map(\.isActive) == [false, true])
    }

    /// Also one `activateAll()` kept because every provider was disabled.
    @Test func providerKeptAtLaunchGoesOnceAnotherProvides() {
        let host = demuxerHost(disabled: [AlphaModule.id, BetaModule.id])
        #expect(host.modules.map(\.isActive) == [true, false])
        #expect(host.setDisabled([AlphaModule.id]).isEmpty)
        #expect(host.modules.map(\.isActive) == [false, true])
    }

    /// Disabling every provider at once keeps the preferred one, as at launch.
    @Test func disablingEveryProviderKeepsThePreferred() {
        let host = demuxerHost(disabled: [])
        #expect(host.setDisabled([AlphaModule.id, BetaModule.id]) == [.wouldLeaveMissing([.demuxer])])
        #expect(host.modules.map(\.isActive) == [true, false])
        #expect(host.modules.map(\.onlyProviderOf) == [[.demuxer], []])
    }

    /// A disabled module kept at launch goes once an added module provides the kind, as an external one replacing it.
    @Test func keptProviderGoesOnceAnAddedModuleProvides() throws {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [.demuxer], disabled: [AlphaModule.id])
        host.activateAll()
        #expect(host.modules.first?.isActive == true)
        try host.add(external(BetaModule.self))
        #expect(host.modules.map(\.isActive) == [false, true])
        #expect(host.modules.map(\.onlyProviderOf) == [[], [.demuxer]])
        #expect(store.demuxerFactories.map(\.id) == ["beta"])
    }

    /// Added while running: placed in the preference order, started unless disabled, also by an earlier `setDisabled`.
    @Test func addedModulesFollowPositionAndDisabled() throws {
        let made = Made()
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)], store: store, player: player, required: [])
        host.activateAll()
        try host.add(
            ModuleEntry(id: "ext.gamma", name: "Gamma", isFirstParty: false) { CapturedModule(demuxer: "gamma") },
            at: .before(RegistrationOwner(id: BetaModule.id))
        )
        #expect(host.modules.map(\.id) == [AlphaModule.id, "ext.gamma", BetaModule.id])
        #expect(store.demuxerFactories.map(\.id) == ["alpha", "gamma", "beta"])

        #expect(host.setDisabled(["ext.delta"]).isEmpty)
        try host.add(ModuleEntry(id: "ext.delta", name: "Delta", isFirstParty: false) { made.total += 1; return BetaModule() })
        #expect(made.total == 0)
        #expect(host.modules.last.map { !$0.isActive && $0.isDisabled } == true)
    }

    /// Added before `activateAll()`: waits for it, which activates first-party modules first wherever it is placed.
    @Test func modulesAddedForActivateAllStartAfterFirstParty() throws {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [])
        try host.add(ModuleEntry(id: "ext.runtime", name: "Runtime", isFirstParty: false) { RuntimeModule() }, at: .first, activate: false)
        #expect(host.modules.map(\.isActive) == [false, false])
        host.activateAll()
        #expect(host.modules.map(\.id) == ["ext.runtime", AlphaModule.id])
        #expect(host.modules.map(\.isActive) == [false, true], "Alpha took the runtime id first")
        #expect(host.modules.first?.failure != nil)
    }

    /// Added disabled before `activateAll()`, it stands in for a missing required kind no built-in module provides.
    @Test func disabledModuleAddedForActivateAllProvidesAMissingKind() throws {
        let host = ModuleHost(
            entries: [ModuleEntry(RuntimeModule.self)], store: store, player: player, required: [.demuxer], disabled: ["ext.gamma"]
        )
        try host.add(ModuleEntry(id: "ext.gamma", name: "Gamma", isFirstParty: false) { CapturedModule(demuxer: "gamma") }, activate: false)
        host.activateAll()
        #expect(host.modules.map(\.isActive) == [true, true])
        #expect(host.modules.last?.onlyProviderOf == [.demuxer])
        #expect(store.demuxerFactories.map(\.id) == ["gamma"])
    }

    /// For a missing kind, disabled built-in modules go first: a disabled external one, e.g. one that crashed Flow, is
    /// not even made while one of them provides it.
    @Test func disabledBuiltInModulesStandInBeforeExternalOnes() throws {
        let made = Made()
        let host = ModuleHost(
            entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [.demuxer], disabled: [AlphaModule.id, "ext.gamma"]
        )
        let gamma = ModuleEntry(id: "ext.gamma", name: "Gamma", isFirstParty: false) {
            made.total += 1
            return CapturedModule(demuxer: "gamma")
        }
        try host.add(gamma, at: .first, activate: false)
        host.activateAll()
        #expect(made.total == 0)
        #expect(host.modules.map(\.isActive) == [false, true])
        #expect(store.demuxerFactories.map(\.id) == ["alpha"])
    }

    /// An external entry, which `retire(_:)` accepts.
    func external(_ type: any FlowModule.Type) -> ModuleEntry {
        ModuleEntry(id: type.id, name: type.name, isFirstParty: false) { type.init() }
    }

    @Test func addRejectsDuplicateAndReservedIDs() {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [])
        #expect(throws: ModuleHostError.duplicateModule(AlphaModule.id)) { try host.add(ModuleEntry(AlphaModule.self)) }
        let reserved = ModuleEntry(id: "dev.lanstar.flow.x", name: "X", isFirstParty: false) { BetaModule() }
        #expect(throws: ModuleHostError.reservedID("dev.lanstar.flow.x")) { try host.add(reserved) }
        let misplaced = ModuleEntry(id: "ext.x", name: "X", isFirstParty: false) { BetaModule() }
        #expect(throws: ModuleHostError.unknownModule("ext.none")) { try host.add(misplaced, at: .after(RegistrationOwner(id: "ext.none"))) }
        #expect(host.modules.map(\.id) == [AlphaModule.id])
    }

    /// Retired: off for good, its slot kept; the only provider of a required kind stays until another provides it.
    @Test func retiredModulesStayOff() throws {
        let host = ModuleHost(
            entries: [external(AlphaModule.self), external(BetaModule.self)],
            store: store,
            player: player,
            required: [.displayRuntime]
        )
        host.activateAll()
        try host.retire(BetaModule.id)
        #expect(host.modules.map(\.isActive) == [true, false])
        #expect(host.modules.map(\.isRetired) == [false, true])
        #expect(throws: ModuleHostError.retired(BetaModule.id)) { try host.setEnabled(true, module: BetaModule.id) }
        host.activateAll()
        #expect(host.modules.last?.isActive == false)
        #expect(throws: ModuleHostError.wouldLeaveMissing([.displayRuntime])) { try host.retire(AlphaModule.id) }
        #expect(host.modules.first.map { $0.isActive && $0.isRetired } == true)
        #expect(host.setDisabled([]).isEmpty, "Kept by retiring, not by modules.disabled")
    }

    /// A retired module kept for a required kind goes once another module provides it: retiring is to stop using it.
    @Test func retiredProviderGoesOnceAnotherProvides() throws {
        let host = ModuleHost(
            entries: [external(AlphaModule.self), external(BetaModule.self)],
            store: store,
            player: player,
            required: [.demuxer],
            disabled: [BetaModule.id]
        )
        host.activateAll()
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer])) { try host.retire(AlphaModule.id) }
        try host.setEnabled(true, module: BetaModule.id)
        #expect(host.modules.map(\.isActive) == [false, true])
        #expect(host.modules.map(\.isRetired) == [true, false])
    }

    /// An external entry whose module and `retire` record in `lifecycle`.
    private func recording(_ id: String, _ lifecycle: Lifecycle) -> ModuleEntry {
        ModuleEntry(
            id: id,
            name: id,
            isFirstParty: false,
            make: { RecordingModule(id, lifecycle: lifecycle) },
            retire: { lifecycle.events.append("retire \(id)") }
        )
    }

    /// `ModuleEntry.retire` runs once per module: at once for one inactive, after `deactivate` for one active.
    @Test func retireRunsOnceTheModuleIsInactive() throws {
        let lifecycle = Lifecycle()
        let host = ModuleHost(
            entries: [recording("ext.a", lifecycle), recording("ext.b", lifecycle)], store: store, player: player, required: [], disabled: ["ext.b"]
        )
        host.activateAll()
        try host.retire("ext.b")
        #expect(lifecycle.events == ["retire ext.b"])
        try host.retire("ext.a")
        #expect(lifecycle.events == ["retire ext.b", "deactivate ext.a", "retire ext.a"])

        try host.retire("ext.a")
        try host.setEnabled(false, module: "ext.b")
        #expect(throws: ModuleHostError.retired("ext.a")) { try host.setEnabled(true, module: "ext.a") }
        host.deactivateAll()
        #expect(lifecycle.events.count == 3)
    }

    /// Kept as the only provider of a required kind, a retired module completes retiring once another provides it.
    @Test func retireWaitsUntilAnotherModuleProvides() throws {
        let lifecycle = Lifecycle()
        let host = ModuleHost(
            entries: [recording("ext.a", lifecycle), recording("ext.b", lifecycle)], store: store, player: player, required: [.demuxer], disabled: ["ext.b"]
        )
        host.activateAll()
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer])) { try host.retire("ext.a") }
        #expect(lifecycle.events.isEmpty)
        try host.setEnabled(true, module: "ext.b")
        #expect(lifecycle.events == ["deactivate ext.a", "retire ext.a"])
    }

    /// Disabling and shutting down retire nothing, also a retired module kept for a required kind.
    @Test func onlyRetiringRunsRetire() throws {
        let lifecycle = Lifecycle()
        let host = ModuleHost(
            entries: [recording("ext.a", lifecycle), recording("ext.b", lifecycle)], store: store, player: player, required: [.demuxer]
        )
        host.activateAll()
        try host.setEnabled(false, module: "ext.b")
        try host.setEnabled(true, module: "ext.b")
        try host.setEnabled(false, module: "ext.b")
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer])) { try host.retire("ext.a") }
        host.deactivateAll()
        #expect(lifecycle.events == ["deactivate ext.b", "deactivate ext.b", "deactivate ext.a"])
    }

    /// First-party modules ship with the app and are never uninstalled.
    @Test func retireRejectsFirstPartyModules() {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self)], store: store, player: player, required: [])
        host.activateAll()
        #expect(throws: ModuleHostError.firstParty(AlphaModule.id)) { try host.retire(AlphaModule.id) }
        #expect(host.modules.first.map { $0.isActive && !$0.isRetired } == true)
    }

    /// Kinds already missing do not block a deactivation: only what the module alone provides counts.
    @Test func kindsMissingBeforeDoNotBlockDeactivation() {
        let host = ModuleHost(entries: [ModuleEntry(BetaModule.self)], store: store, player: player)
        host.activateAll()
        #expect(store.missing(ComponentKind.required).contains(.displayRuntime))
        #expect(throws: ModuleHostError.wouldLeaveMissing([.demuxer])) { try host.setEnabled(false, module: BetaModule.id) }
    }

    /// While a required kind is missing, only disabled modules are tried again, not one that just failed.
    @Test func failedModuleIsMadeOnce() {
        let made = Made()
        let host = ModuleHost(
            entries: [ModuleEntry(id: BrokenModule.id, name: BrokenModule.name) { made.total += 1; return BrokenModule() }],
            store: store,
            player: player,
            required: [.displayRuntime]
        )
        host.activateAll()
        #expect(made.total == 1)
        #expect(host.modules.first.map { !$0.isActive && $0.failure != nil } == true)
    }

    @Test func failedModuleLeavesNoRegistrationsAndKeepsItsReason() {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BrokenModule.self)], store: store, player: player)
        host.activateAll()
        #expect(store.demuxerFactories.map(\.id) == ["alpha"])
        #expect(host.modules.map(\.isActive) == [true, false])
        #expect(host.modules.map(\.failure) == [nil, String(describing: ActivationError())])
        #expect(throws: ModuleHostError.activationFailed(BrokenModule.id, message: String(describing: ActivationError()))) {
            try host.setEnabled(true, module: BrokenModule.id)
        }
        #expect(store.demuxerFactories.map(\.id) == ["alpha"])
    }

    @Test func entryBuiltFromIDAndClosure() throws {
        let host = ModuleHost(
            entries: [
                ModuleEntry(id: "ext.good", name: "ext.good") { CapturedModule(demuxer: "good") },
                ModuleEntry(id: "ext.bad", name: "ext.bad") { CapturedModule(demuxer: nil) },
            ],
            store: store,
            player: player,
            required: []
        )
        host.activateAll()
        #expect(store.demuxerFactories.map(\.id) == ["good"])
        #expect(host.modules.map(\.id) == ["ext.good", "ext.bad"])
        #expect(host.modules.map(\.failure) == [nil, String(describing: ActivationError())])
        try host.setEnabled(false, module: "ext.good")
        try host.setEnabled(true, module: "ext.good")
        #expect(store.demuxerFactories.map(\.id) == ["good"])
    }

    @Test func deactivateAllEmptiesStore() {
        let host = ModuleHost(entries: [ModuleEntry(AlphaModule.self), ModuleEntry(BetaModule.self)], store: store, player: player)
        host.activateAll()
        host.deactivateAll()
        #expect(store.demuxerFactories.isEmpty)
        #expect(store.nodeRuntimes.isEmpty)
    }

    @Test func deactivationRevokesTheContextAModuleKept() throws {
        let module = KeepingModule()
        let host = ModuleHost(entries: [ModuleEntry(id: "keeping", name: "keeping") { module }], store: store, player: player, required: [])
        host.activateAll()
        let context = try #require(module.context)
        try host.setEnabled(false, module: "keeping")
        #expect(throws: RegistrationError.revoked) { try context.components.register(StubDemuxerFactory(id: "late")) }
        #expect(throws: RegistrationError.revoked) {
            try context.vocabulary.register(PropertyDescriptor(PropertyKey<Bool>("keeping.late"), default: false, summary: "Late."))
        }
        #expect(store.demuxerFactories.isEmpty)
        #expect(!player.properties.contains { $0.name == "keeping.late" })
    }

    @Test func moduleVocabularyComesAndGoesWithTheModule() async throws {
        let host = ModuleHost(entries: [ModuleEntry(KeepingModule.self)], store: store, player: player, required: [])
        host.activateAll()
        #expect(player.value(of: KeepingModule.property) == 2)
        #expect(player.commands.contains { $0.name == KeepingModule.command.name })
        #expect(player.bindings.last == InputBinding(KeyChord("k"), InputCommand(KeepingModule.command.name)))

        try host.setEnabled(false, module: KeepingModule.id)
        #expect(!player.properties.contains { $0.name == KeepingModule.property.name })
        #expect(player.value(of: KeepingModule.property) == 0)
        #expect(!player.commands.contains { $0.name == KeepingModule.command.name })
        #expect(!player.bindings.contains { $0.key == KeyChord("k") })
        await #expect(throws: CommandError.unknownCommand(KeepingModule.command.name)) {
            try await player.execute(InputCommand(KeepingModule.command.name))
        }

        try host.setEnabled(true, module: KeepingModule.id)
        #expect(player.value(of: KeepingModule.property) == 2)
        try await player.execute(InputCommand(KeepingModule.command.name))
    }

    @Test func runtimeIDsAreUnique() {
        let host = ModuleHost(
            entries: [ModuleEntry(AlphaModule.self), ModuleEntry(DuplicateRuntimeModule.self)],
            store: store,
            player: player,
            required: []
        )
        host.activateAll()
        // The second registration of "stub" fails the module, which leaves nothing behind.
        #expect(host.modules.map(\.failure) == [nil, String(describing: RegistrationError.duplicate("stub"))])
        #expect(store.demuxerFactories.map(\.id) == ["alpha"])
        #expect(store.runtime(RuntimeID("stub")) is StubRuntime)
        #expect(store.runtime(RuntimeID("other")) == nil)
    }

    @Test func revokingRunsActionsLastFirstAndRevokesHandles() throws {
        let owner = RegistrationOwner(id: "owner")
        let registrar = store.makeRegistrar(owner: owner)
        var order: [Int] = []
        registrar.onRevoke { order.append(1) }
        registrar.onRevoke { order.append(2) }
        store.removeAll(ownedBy: owner)
        #expect(order == [2, 1])
        #expect(registrar.isRevoked)
        #expect(throws: RegistrationError.revoked) { try registrar.register(StubDemuxerFactory(id: "late")) }
        // At once once revoked; a new handle for the owner works.
        registrar.onRevoke { order.append(3) }
        #expect(order == [2, 1, 3])
        try store.makeRegistrar(owner: owner).register(StubDemuxerFactory(id: "again"))
        #expect(store.demuxerFactories.map(\.id) == ["again"])
    }

    @Test func registryTheHostDoesNotProvideIsUnavailable() throws {
        let host = ModuleHost(entries: [ModuleEntry(UnprovidedModule.self)], store: store, player: player, required: [])
        host.activateAll()
        let failure = try #require(host.modules.first?.failure)
        #expect(failure.contains("unavailable"))
        #expect(store.demuxerFactories.isEmpty)
    }
}
