import FlowController
import FlowMedia
import FlowPlayerAPI
import Observation
import Testing

private enum Quality: String, PropertyChoice {
    case low
    case high
}

private let level = PropertyKey<Int>("module.level")
private let quality = PropertyKey<Quality>("module.quality")
private let reset = CommandKey<Int>("module.reset")

/// Properties, commands, and bindings registered and revoked at runtime (docs/architecture/player-api.md#commandproperty-系統).
@MainActor
struct VocabularyTests {
    let player = PlayerController()

    @Test func unregisteredReadsShowThePlaceholder() {
        #expect(player.value(of: level) == 0)
        #expect(player.value(of: PropertyKey<String?>("module.name")) == nil)
        #expect(player.value(of: quality) == .low)
        // Another value type than the registered one reads as unregistered.
        #expect(player.value(of: PropertyKey<Bool>("audio.volume")) == false)
        player.publish(level, 3)
        #expect(player.value(of: level) == 0)
        #expect(throws: PropertyError.unknown("module.level")) { try player.set(level, to: 1) }
        #expect(throws: PropertyError.invalidValue("audio.volume")) { try player.set(PropertyKey<Bool>("audio.volume"), to: true) }
    }

    @Test func registeringAndRevokingIsObservable() throws {
        let module = player.makeRegistrar(owner: "module")
        let catalog = Flag(), value = Flag()
        withObservationTracking { _ = player.properties } onChange: { catalog.set() }
        withObservationTracking { _ = player.value(of: level) } onChange: { value.set() }
        try module.register(PropertyDescriptor(level, default: 2, summary: "Level."))
        #expect(catalog.isSet)
        #expect(value.isSet, "A view that read the placeholder updates")
        #expect(player.properties.last?.name == level.name)

        let revoked = Flag()
        withObservationTracking { _ = player.properties } onChange: { revoked.set() }
        module.revoke()
        #expect(revoked.isSet)
        #expect(!player.properties.contains { $0.name == level.name })
    }

    @Test func observersOutliveTheRegistration() throws {
        var seen: [Int] = []
        let token = player.observe(level) { seen.append($0) }
        let module = player.makeRegistrar(owner: "module")
        try module.register(PropertyDescriptor(level, default: 2, summary: "Level."))
        try player.set(level, to: 5)
        module.revoke()
        try player.makeRegistrar(owner: "again").register(PropertyDescriptor(level, default: 2, summary: "Level."))
        #expect(seen == [2, 5, 0, 2], "Default, set, placeholder, default: values set before revoking are gone")
        _ = token
    }

    @Test func observersByNameSeeEveryValueType() throws {
        var seen: [PropertyValue?] = []
        let token = player.observe(property: level.name) { seen.append($0) }
        let module = player.makeRegistrar(owner: "module")
        try module.register(PropertyDescriptor(level, default: 2, summary: "Level."))
        try player.set(level, to: 5)
        module.revoke()
        // Another value type replaces the typed slot; observers by name stay.
        try player.makeRegistrar(owner: "again").register(PropertyDescriptor(PropertyKey<String>(level.name), default: "a", summary: "Level."))
        #expect(seen == [.int(2), .int(5), nil, .string("a")])
        token.cancel()
        try player.set(property: level.name, to: .string("b"))
        #expect(seen.count == 4)
    }

    @Test func savablePropertiesRegisteredLateStartWithTheSettings() throws {
        #expect(player.replaceUserSettings(["module.level": .int(4)]) == [.unknown("module.level")])
        #expect(player.replaceFileOverrides(["module.quality": .string("high")]) == [.unknown("module.quality")])
        let module = player.makeRegistrar(owner: "module")
        try module.register(PropertyDescriptor(level, default: 1, savable: true, summary: "Level."))
        try module.register(PropertyDescriptor(quality, default: .low, savable: true, summary: "Quality."))
        #expect(player.value(of: level) == 4)
        #expect(player.value(of: quality) == .high)
        // Settings are applied as written: an edit now replaces the late value.
        #expect(player.replaceUserSettings([:]).isEmpty)
        #expect(player.value(of: level) == 1)
    }

    @Test func choicesAreStringsFromAFixedSet() throws {
        let module = player.makeRegistrar(owner: "module")
        try module.register(PropertyDescriptor(quality, default: .high, summary: "Quality."))
        #expect(player.properties.last?.type == .choice(["low", "high"]))
        #expect(player.value(ofProperty: quality.name) == .string("high"))
        try player.set(property: quality.name, to: .string("low"))
        #expect(player.value(of: quality) == .low)
        #expect(throws: PropertyError.invalidValue(quality.name)) { try player.set(property: quality.name, to: .string("medium")) }
    }

    @Test func namesAreTakenOnce() throws {
        player.register(.load) { _ in }
        let module = player.makeRegistrar(owner: "module")
        #expect(throws: RegistrationError.duplicate("audio.volume")) {
            try module.register(PropertyDescriptor(PropertyKey<Double>("audio.volume"), default: 0, summary: "Volume."))
        }
        // The built-in text forms and the engine's handlers are both taken.
        #expect(throws: RegistrationError.duplicate("seek")) { try module.register(CommandKey<Void>("seek"), summary: "Seeks.") {} }
        #expect(throws: RegistrationError.duplicate("load")) { try module.register(CommandKey<Void>("load"), summary: "Loads.") {} }
    }

    @Test func ownersPublishOnlyTheirProperties() throws {
        let module = player.makeRegistrar(owner: "module")
        try module.register(PropertyDescriptor(level, default: 1, readOnly: true, summary: "Level."))
        module.publish(level, 3)
        module.publish(.audioVolume, 5)
        #expect(player.value(of: level) == 3)
        #expect(player.value(of: .audioVolume) == 100)
        module.revoke()
        module.publish(level, 4)
        #expect(throws: RegistrationError.revoked) { try module.register(PropertyDescriptor(level, default: 1, summary: "Level.")) }
        #expect(player.value(of: level) == 0)
    }

    @Test func registeredCommandsRunFromText() async throws {
        let module = player.makeRegistrar(owner: "module")
        var amounts: [Int] = []
        try module.register(reset, arguments: "<amount>", summary: "Resets.", parse: { $0.count == 1 ? Int($0[0]) : nil }) { amounts.append($0) }
        #expect(player.commands.map(\.name) == CommandDescriptor.builtins.map(\.name) + [reset.name])
        #expect(player.commands.last?.usage == "module.reset <amount>")
        #expect(player.commands.last?.summary == "Resets.")
        try await player.execute(InputCommand(reset.name, ["3"]))
        try await player.execute(reset, 4)
        #expect(amounts == [3, 4])
        await #expect(throws: CommandError.invalidArguments("module.reset x")) { try await player.execute(InputCommand(reset.name, ["x"])) }

        module.revoke()
        #expect(player.commands.map(\.name) == CommandDescriptor.builtins.map(\.name))
        await #expect(throws: CommandError.unknownCommand(reset.name)) { try await player.execute(InputCommand(reset.name, ["3"])) }
    }

    @Test func ownerBindingsGoUnderInputConfAndLeaveWithTheOwner() throws {
        let defaults = player.bindings
        let mute = try #require(defaults.firstIndex { $0.key == KeyChord("m") })
        let module = player.makeRegistrar(owner: "module")
        try module.bind(InputBinding(KeyChord("m"), InputCommand(reset.name, ["1"])))
        try module.bind(InputBinding(KeyChord("y"), InputCommand(reset.name, ["0"])))
        #expect(player.bindings[mute].command == InputCommand(reset.name, ["1"]), "Same key replaces in place")
        #expect(player.bindings.last?.key == KeyChord("y"))
        player.replaceUserBindings("y ignore")
        #expect(!player.bindings.contains { $0.key == KeyChord("y") })

        module.revoke()
        player.replaceUserBindings("")
        #expect(player.bindings == defaults)
    }
}
