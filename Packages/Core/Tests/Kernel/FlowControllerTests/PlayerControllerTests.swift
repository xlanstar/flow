import FlowController
import FlowMedia
import FlowPlayerAPI
import Foundation
import Observation
import Synchronization
import Testing

@MainActor
struct PlayerControllerTests {
    @Test func propertiesStartAtDefaults() {
        let player = PlayerController()
        #expect(player.value(of: .playbackRate) == 1)
        #expect(player.value(of: .audioVolume) == 100)
        #expect(player.value(of: .playbackPaused) == false)
        #expect(player.value(of: .playbackDuration) == nil)
    }

    @Test func setNormalizesAndRejects() throws {
        let player = PlayerController()
        try player.set(.playbackRate, to: 10)
        #expect(player.value(of: .playbackRate) == 4)
        try player.set(.audioVolume, to: -5)
        #expect(player.value(of: .audioVolume) == 0)
        try player.set(.videoRotate, to: -90)
        #expect(player.value(of: .videoRotate) == 270)
        #expect(throws: PropertyError.invalidValue("video.rotate")) { try player.set(.videoRotate, to: 45) }
        #expect(throws: PropertyError.invalidValue("playback.rate")) { try player.set(.playbackRate, to: .nan) }
    }

    @Test func readOnlyPropertiesOnlyAcceptPublish() {
        let player = PlayerController()
        #expect(throws: PropertyError.readOnly("playback.position")) {
            try player.set(.playbackPosition, to: MediaTime(seconds: 1))
        }
        player.publish(.playbackPosition, MediaTime(seconds: 2))
        #expect(player.value(of: .playbackPosition) == MediaTime(seconds: 2))
    }

    @Test func rulesComeFromTheCatalogNotTheKey() {
        let player = PlayerController()
        // A caller-built key carries only the name; the registered descriptor decides.
        #expect(throws: PropertyError.readOnly("playback.position")) {
            try player.set(PropertyKey<MediaTime>("playback.position"), to: MediaTime(seconds: 1))
        }
        #expect(throws: PropertyError.unknown("no.such")) { try player.set(PropertyKey<Double>("no.such"), to: 1) }
        #expect(player.value(ofProperty: "no.such") == nil)
    }

    @Test func catalogListsBuiltinsInOrder() {
        let player = PlayerController()
        #expect(player.properties.map(\.name) == [
            "playback.state", "playback.path", "playback.error", "playback.position", "playback.duration", "playback.seekable",
            "playback.tracks",
            "playback.schemes", "playback.paused", "playback.rate", "audio.volume", "audio.mute", "audio.normalize", "audio.passthrough",
            "video.rotate", "video.brightness", "video.contrast", "video.saturation", "video.gamma", "video.sync", "video.display-size",
            "render.scale", "render.scale-light", "render.scalers", "render.tonemap", "render.tonemappers", "render.dither",
            "render.ditherers", "render.frame-nodes", "render.display-nodes", "render.node-types", "sub.track", "sub.delay", "sub.scale", "sub.pos",
            "window.thumbnails",
        ])
        #expect(player.properties.filter(\.isReadOnly).map(\.name) == [
            "playback.state", "playback.path", "playback.error", "playback.position", "playback.duration", "playback.seekable",
            "playback.tracks",
            "playback.schemes", "video.display-size", "render.scalers", "render.tonemappers",
            "render.ditherers", "render.node-types",
        ])
        #expect(player.properties.filter(\.isSavable).map(\.name) == [
            "playback.rate", "audio.volume", "audio.mute", "audio.normalize", "audio.passthrough", "video.rotate", "video.brightness",
            "video.contrast", "video.saturation", "video.gamma", "video.sync", "render.scale", "render.scale-light", "render.tonemap", "render.dither",
            "render.frame-nodes", "render.display-nodes", "sub.scale", "sub.pos",
            "window.thumbnails",
        ])
        #expect(player.properties.map(\.type) == [
            .choice(PlaybackState.allCases.map(\.rawValue)), .optional(.string), .optional(.error), .time, .optional(.time), .bool, .array(.track),
            .array(.string), .bool, .double, .double, .bool, .bool, .bool, .int, .int, .int, .int, .int,
            .choice(VideoSync.allCases.map(\.rawValue)), .optional(.size), .string,
            .choice(ScaleLight.allCases.map(\.rawValue)), .array(.string), .string, .array(.string), .string, .array(.string),
            .array(.object), .array(.object), .array(.nodeType), .optional(.int), .double, .double, .int, .bool,
        ])
        #expect(player.properties.map(\.defaultValue.propertyValue) == [
            .string("idle"), .null, .null, .time(.zero), .null, .bool(false), .array([]), .array([]), .bool(false), .double(1), .double(100),
            .bool(false), .bool(false),
            .bool(false), .int(0), .int(0), .int(0), .int(0), .int(0), .string("display-resample"), .null, .string("bilinear"), .string("auto"), .array([]),
            .string("auto"),
            .array([]), .string("auto"), .array([]), .array([]), .array([]), .array([]), .null, .double(0),
            .double(1), .int(100), .bool(true),
        ])
    }

    @Test func vocabularyPropertiesFollowTheBuiltins() {
        let key = PropertyKey<Int>("app.level")
        let player = PlayerController(vocabulary: FrontendVocabulary(properties: [
            PropertyDescriptor(key, default: 1, savable: true, summary: "A frontend's property.") { (0...3).contains($0) ? $0 : nil },
        ]))
        #expect(player.properties.map(\.name).suffix(2) == ["window.thumbnails", "app.level"])
        #expect(player.value(of: key) == 1)
        #expect(throws: PropertyError.invalidValue("app.level")) { try player.set(key, to: 4) }
        #expect(player.replaceUserSettings(["app.level": .int(2)]).isEmpty)
        #expect(player.value(of: key) == 2)
        #expect(PlayerController().value(ofProperty: "app.level") == nil)
    }

    @Test func untypedAccessSharesTheTypedRules() throws {
        let player = PlayerController()
        try player.set(property: "audio.volume", to: .double(150))
        #expect(player.value(of: .audioVolume) == 100)
        #expect(player.value(ofProperty: "audio.volume") == .double(100))
        // Integral numbers decode as Int; others are invalid.
        try player.set(property: "video.rotate", to: .double(-90))
        #expect(player.value(of: .videoRotate) == 270)
        #expect(throws: PropertyError.invalidValue("video.rotate")) { try player.set(property: "video.rotate", to: .double(90.5)) }
        #expect(throws: PropertyError.invalidValue("audio.mute")) { try player.set(property: "audio.mute", to: .int(1)) }
        #expect(throws: PropertyError.readOnly("playback.duration")) { try player.set(property: "playback.duration", to: .null) }
        #expect(throws: PropertyError.unknown("no.such")) { try player.set(property: "no.such", to: .bool(true)) }
        player.publish(.playbackDuration, MediaTime(seconds: 3))
        #expect(player.value(ofProperty: "playback.duration") == .time(MediaTime(seconds: 3)))
        player.publish(.playbackDuration, nil)
        #expect(player.value(ofProperty: "playback.duration") == .null)
    }

    /// Arrays by name hold each element's encoding; one element of another type makes the whole value invalid.
    @Test func arraysEncodeTheirElements() {
        let player = PlayerController()
        let track = PlayerTrack(kind: .subtitle, number: 1, codec: .movText, language: "eng", isDefault: true)
        player.publish(.playbackTracks, [track])
        #expect(player.value(ofProperty: "playback.tracks") == .array([.track(track)]))
        #expect([PlayerTrack](propertyValue: .array([.track(track)])) == [track])
        #expect([PlayerTrack](propertyValue: .array([.track(track), .int(1)])) == nil)
        #expect([PlayerTrack](propertyValue: .track(track)) == nil)
        #expect(throws: PropertyError.readOnly("playback.tracks")) { try player.set(property: "playback.tracks", to: .array([])) }
    }

    @Test func layersMergeUserFileRuntime() {
        let player = PlayerController()
        var seen: [Double] = []
        let token = player.observe(.audioVolume) { seen.append($0) }
        #expect(player.replaceUserSettings(["audio.volume": .double(50)]).isEmpty)
        #expect(player.replaceFileOverrides(["audio.volume": .int(40)]).isEmpty)
        #expect(player.value(of: .audioVolume) == 40)
        player.replaceFileOverrides([:])
        #expect(player.value(of: .audioVolume) == 50)
        player.replaceUserSettings([:])
        #expect(player.value(of: .audioVolume) == 100)
        #expect(seen == [50, 40, 50, 100])
        _ = token
    }

    @Test func runtimeValuesWinUntilTheirSettingChanges() throws {
        let player = PlayerController()
        player.replaceUserSettings(["audio.volume": .double(50), "audio.mute": .bool(true)])
        try player.set(.audioVolume, to: 70)
        try player.set(.audioMute, to: false)
        // Only the edited setting drops its runtime value.
        player.replaceUserSettings(["audio.volume": .double(60), "audio.mute": .bool(true)])
        #expect(player.value(of: .audioVolume) == 60)
        #expect(player.value(of: .audioMute) == false)
    }

    /// A file's overrides win over adjustments left from the previous file; the other adjustments stay.
    @Test func fileOverridesDropTheirRuntimeValues() throws {
        let player = PlayerController()
        try player.set(.audioVolume, to: 70)
        try player.set(.audioMute, to: true)
        player.replaceFileOverrides(["audio.volume": .double(30)])
        #expect(player.value(of: .audioVolume) == 30)
        #expect(player.value(of: .audioMute))
        try player.set(.audioVolume, to: 50)
        // The same override again still wins: it is another file's.
        player.replaceFileOverrides(["audio.volume": .double(30)])
        #expect(player.value(of: .audioVolume) == 30)
        try player.set(.audioVolume, to: 50)
        player.replaceFileOverrides([:])
        #expect(player.value(of: .audioVolume) == 50)
    }

    @Test func settingsRejectWhatTheyCannotHold() {
        let player = PlayerController()
        let rejected = player.replaceUserSettings([
            "audio.volume": .double(150),
            "audio.mute": .int(1),
            "playback.paused": .bool(true),
            "playback.position": .double(1),
            "no.such": .bool(true),
        ])
        let expected: [PropertyError] = [
            .invalidValue("audio.mute"), .notSavable("playback.paused"), .readOnly("playback.position"), .unknown("no.such"),
        ]
        #expect(rejected.count == expected.count && expected.allSatisfy(rejected.contains))
        // Normalized like `set`.
        #expect(player.value(of: .audioVolume) == 100)
        #expect(player.value(of: .audioMute) == false)
        #expect(player.value(of: .playbackPaused) == false)
    }

    @Test func descriptorsNormalizeOnlyTheirValueType() throws {
        let rate = try #require(PlayerController().properties.first { $0.name == "playback.rate" })
        #expect(rate.normalize(10.0) == 4)
        #expect(rate.normalize(10) == nil)
        let duration = try #require(PlayerController().properties.first { $0.name == "playback.duration" })
        #expect(duration.normalize(MediaTime?.none) == .some(nil))
    }

    @Test(arguments: [
        (PropertyValue.double(1.5), MediaTime?.some(MediaTime(seconds: 1.5))),
        (.int(2), MediaTime(seconds: 2)),
        (.null, nil),
    ])
    func optionalTimesDecodeSeconds(value: PropertyValue, expected: MediaTime?) {
        #expect(MediaTime?(propertyValue: value) == .some(expected))
        #expect(MediaTime?(propertyValue: .bool(true)) == nil)
        #expect(MediaTime(propertyValue: .double(.infinity)) == nil)
    }

    @Test func observersSeeChangesOnlyUntilCancelled() throws {
        let player = PlayerController()
        var seen: [Double] = []
        let token = player.observe(.audioVolume) { seen.append($0) }
        try player.set(.audioVolume, to: 50)
        try player.set(.audioVolume, to: 50) // unchanged: no callback
        try player.set(.audioVolume, to: 70)
        token.cancel()
        try player.set(.audioVolume, to: 80)
        #expect(seen == [50, 70])
    }

    @Test func releasingTokenStopsObservation() throws {
        let player = PlayerController()
        var count = 0
        do {
            let token = player.observe(.audioMute) { _ in count += 1 }
            try player.set(.audioMute, to: true)
            _ = token
        }
        try player.set(.audioMute, to: false)
        #expect(count == 1)
    }

    @Test func observationTrackingFiresPerProperty() throws {
        let player = PlayerController()
        let flag = Flag()
        withObservationTracking {
            _ = player.value(of: .playbackRate)
        } onChange: {
            flag.set()
        }
        try player.set(.audioVolume, to: 10)
        #expect(!flag.isSet, "Other properties must not invalidate a view that reads playback.rate")
        try player.set(.playbackRate, to: 2)
        #expect(flag.isSet)
    }

    @Test func commandsDispatchToRegisteredHandler() async throws {
        let player = PlayerController()
        var requests: [SeekRequest] = []
        player.register(.seek) { requests.append($0) }
        try await player.execute(.seek, SeekRequest(to: MediaTime(seconds: 3), mode: .keyframe))
        #expect(requests == [SeekRequest(to: MediaTime(seconds: 3), mode: .keyframe)])
        await #expect(throws: CommandError.unknownCommand("play")) { try await player.execute(.play) }
    }

    @Test func addNormalizesLikeSet() async throws {
        let player = PlayerController()
        try player.set(.audioVolume, to: 97)
        try await player.execute(.add, AddRequest(.audioVolume, by: 5))
        #expect(player.value(of: .audioVolume) == 100)
        try await player.execute(.add, AddRequest("audio.volume", by: -150))
        #expect(player.value(of: .audioVolume) == 0)
        // Integer properties take integral amounts; rotation wraps through its normalization.
        try await player.execute(.add, AddRequest(.videoRotate, by: -90))
        #expect(player.value(of: .videoRotate) == 270)
        // Color adjustments stop at mpv's ±100.
        try await player.execute(.add, AddRequest(.videoBrightness, by: 1))
        #expect(player.value(of: .videoBrightness) == 1)
        try await player.execute(.add, AddRequest("video.gamma", by: -101))
        #expect(player.value(of: .videoGamma) == -100)
        try player.set(property: "video.saturation", to: .int(250))
        #expect(player.value(of: .videoSaturation) == 100)
        // Subtitle steps add up without drift; scale and position stop at their ends.
        for _ in 0..<3 {
            try await player.execute(.add, AddRequest(.subDelay, by: 0.1))
        }
        #expect(player.value(of: .subDelay) == 0.3)
        try player.set(.subDelay, to: -1e9)
        #expect(player.value(of: .subDelay) == -3600)
        try await player.execute(.add, AddRequest(.subScale, by: 0.1))
        #expect(player.value(of: .subScale) == 1.1)
        try await player.execute(.add, AddRequest(.subScale, by: -5))
        #expect(player.value(of: .subScale) == 0.1)
        try await player.execute(.add, AddRequest(.subPos, by: 1))
        #expect(player.value(of: .subPos) == 100)
        try await player.execute(.add, AddRequest(.subPos, by: -150))
        #expect(player.value(of: .subPos) == 0)
        await #expect(throws: PropertyError.invalidValue("video.rotate")) {
            try await player.execute(.add, AddRequest(.videoRotate, by: 0.5))
        }
        await #expect(throws: PropertyError.invalidValue("audio.mute")) { try await player.execute(.add, AddRequest(.audioMute, by: 1)) }
        await #expect(throws: PropertyError.invalidValue("audio.volume")) {
            try await player.execute(.add, AddRequest(.audioVolume, by: .infinity))
        }
        await #expect(throws: PropertyError.readOnly("playback.position")) {
            try await player.execute(.add, AddRequest(.playbackPosition, by: 1))
        }
        await #expect(throws: PropertyError.unknown("no.such")) { try await player.execute(.add, AddRequest("no.such", by: 1)) }
    }

    @Test func cycleTogglesBools() async throws {
        let player = PlayerController()
        try await player.execute(.cycle, CycleRequest(.audioMute))
        #expect(player.value(of: .audioMute))
        try await player.execute(.cycle, CycleRequest(.audioMute, .down))
        #expect(!player.value(of: .audioMute))
        await #expect(throws: PropertyError.invalidValue("audio.volume")) {
            try await player.execute(.cycle, CycleRequest(.audioVolume))
        }
        await #expect(throws: PropertyError.readOnly("playback.state")) {
            try await player.execute(.cycle, CycleRequest(.playbackState))
        }
    }

    @Test(arguments: [
        (1.0, CycleRequest.Direction.up, 1.25),
        (1.0, .down, 0.75),
        (2.0, .up, 2.0),
        (0.5, .down, 0.5),
        (1.1, .up, 1.25),
        (1.1, .down, 1.0),
        (0.25, .up, 0.5),
        (4.0, .down, 2.0),
    ])
    func cycleStepsStopAtTheEnds(from rate: Double, direction: CycleRequest.Direction, expected: Double) async throws {
        let player = PlayerController()
        try player.set(.playbackRate, to: rate)
        try await player.execute(.cycle, CycleRequest(.playbackRate, direction))
        #expect(player.value(of: .playbackRate) == expected)
    }

    @Test(arguments: [
        (0, CycleRequest.Direction.up, 90),
        (270, .up, 0),
        (0, .down, 270),
        (180, .down, 90),
    ])
    func cycleWrapsTheRotation(from degrees: Int, direction: CycleRequest.Direction, expected: Int) async throws {
        let player = PlayerController()
        try player.set(.videoRotate, to: degrees)
        try await player.execute(.cycle, CycleRequest(.videoRotate, direction))
        #expect(player.value(of: .videoRotate) == expected)
    }

    /// A choice's cases in order, wrapping around.
    @Test func cycleWrapsThroughChoices() async throws {
        let player = PlayerController()
        var seen: [ScaleLight] = []
        for _ in ScaleLight.allCases {
            try await player.execute(.cycle, CycleRequest(.renderScaleLight))
            seen.append(player.value(of: .renderScaleLight))
        }
        #expect(seen == [.linear, .sigmoid, .gamma, .auto])
        try await player.execute(.cycle, CycleRequest(.renderScaleLight, .down))
        #expect(player.value(of: .renderScaleLight) == .gamma)
    }

    /// The fixed values, then the registered node ids; a missing id goes to the first.
    @Test func cycleWrapsThroughFixedValuesAndNodeIDs() async throws {
        let player = PlayerController()
        player.publish(.renderScalers, ["lanczos", "ewa"])
        var seen: [String] = []
        for _ in 0..<4 {
            try await player.execute(.cycle, CycleRequest(.renderScale))
            seen.append(player.value(of: .renderScale))
        }
        #expect(seen == ["auto", "lanczos", "ewa", "bilinear"])
        try await player.execute(.cycle, CycleRequest(.renderScale, .down))
        #expect(player.value(of: .renderScale) == "ewa")
        try player.set(.renderScale, to: "gone")
        try await player.execute(.cycle, CycleRequest(.renderScale))
        #expect(player.value(of: .renderScale) == "bilinear")
        for key in [PropertyKey<String>.renderToneMap, .renderDither] {
            try await player.execute(.cycle, CycleRequest(key))
        }
        #expect(player.value(of: .renderToneMap) == "system" && player.value(of: .renderDither) == "no")
    }

    /// `cycle sub.track` goes off → 1 → 2 → off up, the other way down, counting only subtitle tracks.
    @Test func cycleWrapsThroughTheSubtitleTracks() async throws {
        let player = PlayerController()
        player.publish(.playbackTracks, [
            PlayerTrack(kind: .video, number: 1, codec: .h264),
            PlayerTrack(kind: .subtitle, number: 1, codec: .movText),
            PlayerTrack(kind: .audio, number: 1, codec: .aac),
            PlayerTrack(kind: .subtitle, number: 2, codec: .movText),
        ])
        var seen: [Int?] = []
        for _ in 0..<3 {
            try await player.execute(.cycle, CycleRequest(.subTrack))
            seen.append(player.value(of: .subTrack))
        }
        #expect(seen == [1, 2, nil])
        seen = []
        for _ in 0..<3 {
            try await player.execute(.cycle, CycleRequest(.subTrack, .down))
            seen.append(player.value(of: .subTrack))
        }
        #expect(seen == [2, 1, nil])
        // A number beyond the tracks counts as the last.
        try player.set(.subTrack, to: 5)
        try await player.execute(.cycle, CycleRequest(.subTrack))
        #expect(player.value(of: .subTrack) == nil)
        try await player.execute(.cycle, CycleRequest(.subTrack, .down))
        #expect(player.value(of: .subTrack) == 2)
    }

    @Test func cycleWithoutSubtitleTracksStaysOff() async throws {
        let player = PlayerController()
        try await player.execute(.cycle, CycleRequest(.subTrack))
        #expect(player.value(of: .subTrack) == nil)
    }

    @Test func rateStepsCoverHalfToDouble() throws {
        let rate = try #require(PlayerController().properties.first { $0.name == "playback.rate" })
        let steps = rate.steps.compactMap { Double(propertyValue: $0) }
        #expect(steps == [0.5, 0.75, 1, 1.25, 1.5, 2])
        #expect(PlayerController().properties.filter { !$0.steps.isEmpty }.map(\.name) == ["playback.rate", "video.rotate"])
    }

    @Test func eventsReachHandlersInRegistrationOrder() {
        let player = PlayerController()
        var log: [String] = []
        let first = player.onEvent { log.append("first \($0)") }
        let second = player.onEvent { _ in log.append("second") }
        player.emit(.playbackRestart)
        #expect(log == ["first playbackRestart", "second"])
        _ = (first, second)
    }

    @Test func statisticsAreZeroUntilProvidedThenPulledOnEachRead() {
        let player = PlayerController()
        #expect(player.statistics.playback == PlayerStatistics.Playback() && player.statistics.display == nil)
        var reads = 0
        player.provideStatistics {
            reads += 1
            return PlayerStatistics(playback: PlayerStatistics.Playback(framesRendered: UInt64(reads)), planPassCount: 1)
        }
        #expect(reads == 0)
        #expect(player.statistics.playback.framesRendered == 1)
        #expect(player.statistics.playback.framesRendered == 2)
    }
}

/// Set from Observation's `onChange`, which may run off the main actor.
final class Flag: Sendable {
    private let storage = Mutex(false)
    func set() { storage.withLock { $0 = true } }
    var isSet: Bool { storage.withLock { $0 } }
}
