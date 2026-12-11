import FlowModuleSDK
import FlowModuleSDKTesting
import Testing

/// Registers nothing in `activate` and keeps its registry, for tests to register through.
final class PropertyModule: FlowModule {
    static let uses: Set<Capability> = [.vocabularyProperty]
    @MainActor static var registry: ComponentRegistry?

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        Self.registry = components
    }
}

@MainActor
struct PropertyTests {
    static let prefix = "com.example.sample."

    @Test(arguments: [
        PropertyDescriptor(name: "com.example.sample.on", kind: .bool(default: true), summary: "On."),
        PropertyDescriptor(name: "com.example.sample.count", kind: .int(default: 3), savable: true, summary: "Count."),
        PropertyDescriptor(name: "com.example.sample.level", kind: .int(default: -2, range: -5...5), summary: "Level."),
        PropertyDescriptor(name: "com.example.sample.strength", kind: .double(default: 0.5, range: 0...1), summary: "Strength."),
        PropertyDescriptor(name: "com.example.sample.gain", kind: .double(default: 2), summary: "Gain."),
        PropertyDescriptor(name: "com.example.sample.limits", kind: .int(default: 0, range: .min ... .max), summary: "Limits."),
        PropertyDescriptor(name: "com.example.sample.positive", kind: .double(default: 1, range: 0 ... .infinity), summary: "Positive."),
        PropertyDescriptor(name: "com.example.sample.label", kind: .string(default: ""), summary: "Label."),
        PropertyDescriptor(name: "com.example.sample.mode", kind: .choice(default: "best", choices: ["fast", "best"]), summary: "Mode."),
    ])
    func jsonReadsAsWritten(_ property: PropertyDescriptor) throws {
        #expect(try PropertyDescriptor(json: property.abiJSON, namePrefix: Self.prefix) == property)
    }

    /// Flow's checks and messages, which FlowExternalTests check of Flow.
    @Test(arguments: [
        ("[]", "property: not a JSON object"),
        (#"{"type": "bool"}"#, "property: no name"),
        (#"{"name": "com.example.other.x"}"#, #"property: name "com.example.other.x" must start with "com.example.sample." (the manifest's id and a dot)"#),
        (#"{"name": "com.example.sample."}"#, #"property: name "com.example.sample." must start with "com.example.sample." (the manifest's id and a dot)"#),
        (#"{"name": "com.example.sample.x"}"#, "property: no summary"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "savable": 1}"#, "property: savable is not a boolean"),
        (#"{"name": "com.example.sample.x", "summary": "X."}"#, "property: no type"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "time"}"#, "property: unknown type time"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "bool", "default": 1}"#, "property: default is not a boolean"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "int", "default": 0.5}"#, "property: default is not an integer"),
        (
            #"{"name": "com.example.sample.x", "summary": "X.", "type": "int", "default": 0, "maximum": 9223372036854775808}"#,
            "property: maximum is not an integer"
        ),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "int", "default": 0, "minimum": 2, "maximum": 1}"#, "property: minimum is above maximum"),
        (
            #"{"name": "com.example.sample.x", "summary": "X.", "type": "double", "default": 2, "maximum": 1}"#,
            "property: default is outside minimum ... maximum"
        ),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "double", "default": "2"}"#, "property: default is not a number"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "string"}"#, "property: default is not a string"),
        (#"{"name": "com.example.sample.x", "summary": "X.", "type": "choice", "default": "a", "choices": []}"#, "property: no choices"),
        (
            #"{"name": "com.example.sample.x", "summary": "X.", "type": "choice", "default": "c", "choices": ["a", "b"]}"#,
            "property: default is not one of the choices"
        ),
    ])
    func jsonFailsAsInFlow(_ json: String, _ message: String) {
        #expect(throws: ModuleError(.failed, message)) { try PropertyDescriptor(json: json, namePrefix: Self.prefix) }
    }

    /// JSON has no NaN; Flow then names the default rather than a missing name.
    @Test func nonFiniteDefaultIsNotANumber() {
        let property = PropertyDescriptor(name: "com.example.sample.x", kind: .double(default: .nan), summary: "X.")
        #expect(throws: ModuleError(.failed, "property: default is not a number")) {
            try PropertyDescriptor(json: property.abiJSON, namePrefix: Self.prefix)
        }
    }

    @Test func registersUntilDeactivated() throws {
        let host = try TestHost(PropertyModule.self)
        try host.activate()
        let registry = try #require(PropertyModule.registry)
        let mode = PropertyDescriptor(name: "com.example.sample.mode", kind: .choice(default: "fast", choices: ["fast", "best"]), summary: "Mode.")
        try registry.register(mode)
        #expect(host.property("mode") == mode)
        #expect(throws: ModuleError(.duplicate, "com.example.sample.mode is registered")) { try registry.register(mode) }
        host.deactivate()
        #expect(host.properties.isEmpty)
        #expect(throws: ModuleError(.revoked, "the module is deactivated")) { try registry.register(mode) }
    }

    @Test func needsFlowsCapability() throws {
        let host = try TestHost(PropertyModule.self, capabilities: Capability.all.subtracting([.vocabularyProperty]))
        try host.activate()
        let registry = try #require(PropertyModule.registry)
        #expect(throws: ModuleError(.incompatible, "Flow lacks vocabulary.property")) {
            try registry.register(PropertyDescriptor(name: "com.example.sample.on", kind: .bool(default: false), summary: "On."))
        }
        #expect(host.properties.isEmpty)
    }
}
