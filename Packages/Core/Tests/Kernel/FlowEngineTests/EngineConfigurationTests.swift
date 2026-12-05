import FlowEngine
import Testing

struct EngineConfigurationTests {
    static func changed(_ change: (inout EngineConfiguration) -> Void) -> EngineConfiguration {
        var config = EngineConfiguration()
        change(&config)
        return config
    }

    @Test func defaultsAreValid() {
        #expect(EngineConfiguration().violations.isEmpty)
    }

    /// Each broken constraint reports one violation naming the field it breaks.
    @Test(arguments: [
        ("videoFrameLowWater", changed { $0.videoFrameLowWater = 5 }),
        ("videoFrameLowWater", changed { $0.videoFrameLowWater = -1 }),
        ("packetLowWater", changed { $0.packetLowWater = 64 }),
        ("packetReadahead", changed { $0.packetReadahead = 2048 }),
        ("audioLowWater", changed { $0.audioLowWater = 0.5 }),
        ("audioLowWater", changed { $0.audioLowWater = -0.1 }),
        ("overlayLowWater", changed { $0.overlayLowWater = 8 }),
        ("overlayLookahead", changed { $0.overlayLookahead = 0 }),
        ("frameGraphPrereadSeconds", changed { $0.frameGraphPrereadSeconds = 0 }),
        ("frameGraphPrereadSeconds", changed { $0.frameGraphPrereadBytes = 0 }),
    ])
    func reportsBrokenConstraint(field: String, config: EngineConfiguration) {
        #expect(config.violations.count == 1)
        #expect(config.violations.first?.hasPrefix(field) == true)
    }
}
