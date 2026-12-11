@testable import FlowExternal
import FlowModuleABI
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Testing

/// `register_property` of a registry the module `com.example.synthetic` activated with.
@MainActor
struct NativePropertyTests {
    let registrar = RecordingComponentRegistrar()

    private func makeRegistry(capabilities: Set<String> = NativeHost.capabilities, uses: Set<String> = NativeHost.capabilities) -> NativeRegistry {
        let registry = NativeRegistry(
            moduleID: "com.example.synthetic", capabilities: capabilities, uses: uses,
            lifetime: .passRetained(ModuleLifetime()), releases: MainThreadRelease()
        )
        registry.registry = registrar
        registry.vocabulary = registrar.vocabulary
        return registry
    }

    private func register(_ json: String, with registry: NativeRegistry) -> (code: Int32, message: String) {
        withModuleError { error in
            withFlowStr(json) { registry.vtable.pointee.register_property(registry.vtable.pointee.ctx, $0, error) }
        }
    }

    /// SPEC.md's `strength`, of each SDK's example through the loader.
    @Test(arguments: SDKExample.available) func sdkExamplesRegisterTheirStrength(_ example: SDKExample) async throws {
        let properties = try await ActivatedSDKModule(example).registrar.vocabulary.properties
        let strength = try #require(properties.first)
        #expect(properties.count == 1)
        #expect(strength.name == "\(example.moduleID).strength" && strength.type == .double && strength.isSavable)
        #expect(strength.summary == "Strength of the example's nodes, 0 ... 100 (clamped).")
        #expect(strength.defaultValue.propertyValue == .double(40))
        #expect(strength.normalize(propertyValue: .double(-1)) == .double(0))
    }

    @Test func numbersClampToTheirRange() {
        let registry = makeRegistry()
        let strength = #"""
        {"name": "com.example.synthetic.strength", "type": "double", "default": 40, "minimum": 0, "maximum": 100, \#
        "savable": true, "summary": "Strength."}
        """#
        let level = #"{"name": "com.example.synthetic.level", "type": "int", "default": 2, "minimum": -5, "maximum": 5, "summary": "Level."}"#
        #expect(register(strength, with: registry).code == FLOW_OK)
        #expect(register(level, with: registry).code == FLOW_OK)

        let properties = registrar.vocabulary.properties
        #expect(properties.map(\.name) == ["com.example.synthetic.strength", "com.example.synthetic.level"])
        #expect(properties.map(\.type) == [.double, .int])
        #expect(properties.map(\.isSavable) == [true, false])
        #expect(properties.map(\.summary) == ["Strength.", "Level."])
        #expect(properties.map(\.defaultValue.propertyValue) == [.double(40), .int(2)])
        #expect(properties[0].normalize(propertyValue: .double(150)) == .double(100))
        #expect(properties[0].normalize(propertyValue: .double(.nan)) == nil)
        #expect(properties[1].normalize(propertyValue: .int(-9)) == .int(-5))
    }

    /// Integers are read exactly, so SDKs may write a range to the type's limits.
    @Test func integersReachTheirLimits() {
        let registry = makeRegistry()
        let json = #"""
        {"name": "com.example.synthetic.count", "type": "int", "default": 9223372036854775807, \#
        "minimum": -9223372036854775808, "maximum": 9223372036854775807, "summary": "Count."}
        """#
        #expect(register(json, with: registry).code == FLOW_OK)
        let count = registrar.vocabulary.properties.first
        #expect(count?.defaultValue.propertyValue == .int(.max))
        #expect(count?.normalize(propertyValue: .int(.min)) == .int(.min))
    }

    @Test func otherTypes() {
        let registry = makeRegistry()
        for json in [
            #"{"name": "com.example.synthetic.on", "type": "bool", "default": true, "summary": "On."}"#,
            #"{"name": "com.example.synthetic.gain", "type": "double", "default": -1.5, "summary": "Gain."}"#,
            #"{"name": "com.example.synthetic.label", "type": "string", "default": "", "summary": "Label."}"#,
            #"{"name": "com.example.synthetic.mode", "type": "choice", "default": "best", "choices": ["fast", "best"], "summary": "Mode."}"#,
        ] {
            #expect(register(json, with: registry).code == FLOW_OK, "\(json)")
        }
        let properties = registrar.vocabulary.properties
        #expect(properties.map(\.type) == [.bool, .double, .string, .string])
        #expect(properties.map(\.defaultValue.propertyValue) == [.bool(true), .double(-1.5), .string(""), .string("best")])
        #expect(properties[1].normalize(propertyValue: .double(-1e9)) == .double(-1e9))
        #expect(properties[3].choices == ["fast", "best"])
        #expect(properties[3].normalize(propertyValue: .string("fast")) == .string("fast"))
        #expect(properties[3].normalize(propertyValue: .string("slow")) == nil)
    }

    /// As FlowModuleSDKTests' `PropertyTests` expect of `TestHost`.
    @Test(arguments: [
        ("[]", "property: not a JSON object"),
        (#"{"type": "bool"}"#, "property: no name"),
        (#"{"name": "com.example.other.x"}"#, #"property: name "com.example.other.x" must start with "com.example.synthetic." (the manifest's id and a dot)"#),
        (
            #"{"name": "com.example.synthetic."}"#,
            #"property: name "com.example.synthetic." must start with "com.example.synthetic." (the manifest's id and a dot)"#
        ),
        (#"{"name": "com.example.synthetic.x"}"#, "property: no summary"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "savable": 1}"#, "property: savable is not a boolean"),
        (#"{"name": "com.example.synthetic.x", "summary": "X."}"#, "property: no type"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "time"}"#, "property: unknown type time"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "bool", "default": 1}"#, "property: default is not a boolean"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "int", "default": 0.5}"#, "property: default is not an integer"),
        (
            #"{"name": "com.example.synthetic.x", "summary": "X.", "type": "int", "default": 0, "maximum": 9223372036854775808}"#,
            "property: maximum is not an integer"
        ),
        (
            #"{"name": "com.example.synthetic.x", "summary": "X.", "type": "int", "default": 0, "minimum": 2, "maximum": 1}"#,
            "property: minimum is above maximum"
        ),
        (
            #"{"name": "com.example.synthetic.x", "summary": "X.", "type": "double", "default": 2, "maximum": 1}"#,
            "property: default is outside minimum ... maximum"
        ),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "double", "default": "2"}"#, "property: default is not a number"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "string"}"#, "property: default is not a string"),
        (#"{"name": "com.example.synthetic.x", "summary": "X.", "type": "choice", "default": "a", "choices": []}"#, "property: no choices"),
        (
            #"{"name": "com.example.synthetic.x", "summary": "X.", "type": "choice", "default": "c", "choices": ["a", "b"]}"#,
            "property: default is not one of the choices"
        ),
    ])
    func refusesInvalidDescriptors(_ json: String, _ message: String) {
        let registry = makeRegistry()
        let result = register(json, with: registry)
        #expect(result.code == FLOW_ERROR_FAILED)
        #expect(result.message == message)
        #expect(registrar.vocabulary.properties.isEmpty)
        #expect(registry.refusals.count == 1)
    }

    @Test func refusesATakenName() {
        let registry = makeRegistry()
        let json = #"{"name": "com.example.synthetic.on", "type": "bool", "default": false, "summary": "On."}"#
        #expect(register(json, with: registry).code == FLOW_OK)
        let again = register(json, with: registry)
        #expect(again.code == FLOW_ERROR_DUPLICATE)
        #expect(again.message == "com.example.synthetic.on is registered")
        #expect(registry.refusals == ["com.example.synthetic.on: com.example.synthetic.on is registered"])
    }

    @Test func needsTheCapabilityOnBothSides() {
        let json = #"{"name": "com.example.synthetic.on", "type": "bool", "default": false, "summary": "On."}"#
        let flowLacks = register(json, with: makeRegistry(capabilities: NativeHost.capabilities.subtracting([FLOW_CAP_VOCABULARY_PROPERTY])))
        #expect(flowLacks.code == FLOW_ERROR_INCOMPATIBLE)
        #expect(flowLacks.message == "Flow lacks vocabulary.property")
        let moduleLacks = register(json, with: makeRegistry(uses: NativeHost.capabilities.subtracting([FLOW_CAP_VOCABULARY_PROPERTY])))
        #expect(moduleLacks.code == FLOW_ERROR_INCOMPATIBLE)
        #expect(moduleLacks.message == "vocabulary.property is not in the module's uses; add it (C: FlowModule.uses, Swift: uses, Rust: USES)")
        #expect(registrar.vocabulary.properties.isEmpty)
    }

    @Test func revokedOutsideAnActivation() {
        let registry = makeRegistry()
        registry.vocabulary = nil
        let json = #"{"name": "com.example.synthetic.on", "type": "bool", "default": false, "summary": "On."}"#
        #expect(register(json, with: registry) == (FLOW_ERROR_REVOKED, "the module is deactivated"))
    }
}
