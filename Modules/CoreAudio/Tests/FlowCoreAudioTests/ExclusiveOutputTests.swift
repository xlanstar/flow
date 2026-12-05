@testable import FlowCoreAudio
import CoreAudio
import FlowMedia
import FlowModuleAPI
import FlowTestSupport
import Synchronization
import Testing

/// Writes a repeating run of 16-bit words as bursts (`Float(word) / 32768`), continuing across pulls, and records each
/// pull.
final class BurstSource: AudioRenderSource {
    let words: [Int16]
    let channels: Int
    let pulls = Mutex<[(timestamp: AudioTimestamp, frames: Int)]>([])
    let formatChanges = Atomic<Int>(0)
    private let next = Atomic<Int>(0)

    init(words: [Int16] = [0x72, 0xF8, 0x1F, 0x4E], channels: Int = 2) {
        self.words = words
        self.channels = channels
    }

    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, timestamp: AudioTimestamp) -> Bool {
        let start = next.add(frameCount * channels, ordering: .relaxed).oldValue
        for index in 0..<frameCount * channels {
            buffer[index] = Float(words[(start + index) % words.count]) / 32_768
        }
        pulls.withLock { $0.append((timestamp, frameCount)) }
        return true
    }

    func outputFormatDidChange() { formatChanges.add(1, ordering: .relaxed) }

    /// The words `count` samples from the start would be.
    func expected(_ count: Int, from start: Int = 0) -> [Int16] {
        (start..<start + count).map { words[$0 % words.count] }
    }
}

struct ExclusiveOutputTests {
    static let ac3 = PCMFormat(sampleRate: 48_000, channelCount: 2, passthrough: .ac3)
    static let pcm = AudioStreamRangedDescription.pcmFloat(48_000).mFormat

    let hardware = FakeAudioHardware.hdmi()
    let claims = ExclusiveClaims()
    var factory: ExclusiveOutputFactory<FakeAudioHardware> { ExclusiveOutputFactory(hardware: hardware, claims: claims) }

    func makeOutput(_ source: BurstSource = BurstSource()) throws -> any AudioOutput {
        try factory.make(source: source, preferred: Self.ac3)
    }

    /// Device 10 and its stream as before any claim.
    func expectUntouched(sourceLocation: SourceLocation = #_sourceLocation) {
        let device = hardware.device(10)
        #expect(device.hogMode == -1, sourceLocation: sourceLocation)
        #expect(device.mixing == true, sourceLocation: sourceLocation)
        #expect(hardware.stream(100)?.format.isSameFormat(as: Self.pcm) == true, sourceLocation: sourceLocation)
        #expect(!hardware.isRunning, sourceLocation: sourceLocation)
        #expect(claims.devices.isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: Factory

    @Test("Passthrough only for bursts the default device has a non-mixable format for, and that no other process holds")
    func supportsPassthrough() {
        #expect(factory.supportsPassthrough(Self.ac3))
        #expect(!factory.supportsPassthrough(PCMFormat(sampleRate: 48_000, channelCount: 2)))
        #expect(!factory.supportsPassthrough(PCMFormat(sampleRate: 44_100, channelCount: 2, passthrough: .ac3)))
        hardware.state.withLock { $0.devices[10]?.hogMode = FakeAudioHardware.otherPID }
        #expect(!factory.supportsPassthrough(Self.ac3))
        hardware.state.withLock {
            $0.devices[10]?.hogMode = -1
            $0.defaultDevice = 20
        }
        #expect(!factory.supportsPassthrough(Self.ac3), "Speakers without AC-3")
    }

    @Test("Decoded audio is left to the PCM output")
    func makeRejectsPCM() {
        #expect(throws: ExclusiveOutputError.decodedAudio) {
            try factory.make(source: BurstSource(), preferred: PCMFormat(sampleRate: 48_000, channelCount: 2))
        }
        #expect(throws: ExclusiveOutputError.unsupported(PCMFormat(sampleRate: 32_000, channelCount: 2, passthrough: .ac3))) {
            try factory.make(source: BurstSource(), preferred: PCMFormat(sampleRate: 32_000, channelCount: 2, passthrough: .ac3))
        }
    }

    @Test("The output adopts exactly the bursts and claims nothing until started")
    func makeClaimsNothing() throws {
        let output = try makeOutput()
        #expect(output.format == Self.ac3)
        #expect(output.updateFormat() == Self.ac3)
        expectUntouched()
    }

    // MARK: Claim and restore

    @Test("Start takes the device, stops mixing, sets the AC-3 format, and starts IO; stop undoes it in reverse")
    func startAndStop() throws {
        let output = try makeOutput()
        try output.start()
        let device = hardware.device(10)
        #expect(device.hogMode == FakeAudioHardware.ownPID)
        #expect(device.mixing == false)
        #expect(hardware.stream(100)?.format.mFormatID == kAudioFormat60958AC3)
        #expect(hardware.isRunning)
        #expect(claims.devices == [10])
        try output.start()
        output.stop()
        output.stop()
        expectUntouched()
        #expect(hardware.changes == [
            "hog 10 4242", "mixing 10 false", "format 100 'cac3'", "start 10",
            "stop 10", "format 100 'lpcm'", "mixing 10 true", "hog 10 -1",
        ])
    }

    @Test("A device whose mixing cannot change, already in the format, is only taken and given back")
    func onlyHogMode() throws {
        hardware.state.withLock { state in
            state.devices[10]?.mixing = nil
            state.streams[100]?.format = AudioStreamRangedDescription.ac3(48_000).mFormat
        }
        let output = try makeOutput()
        try output.start()
        output.stop()
        #expect(hardware.changes == ["hog 10 4242", "start 10", "stop 10", "hog 10 -1"])
    }

    @Test("A stream in the mixable twin of the chosen non-mixable PCM is switched, restored at stop, and watched")
    func mixableTwin() throws {
        let truehd = PCMFormat(sampleRate: 192_000, channelCount: 8, passthrough: .truehd)
        let mixable = AudioStreamRangedDescription.pcm16(192_000, channels: 8, mixable: true).mFormat
        hardware.state.withLock { state in
            state.devices[10]?.mixing = nil
            state.streams[100] = FakeAudioHardware.Stream(
                available: [.pcm16(192_000, channels: 8, mixable: true), .pcm16(192_000, channels: 8)], format: mixable
            )
        }
        let source = BurstSource(channels: 8)
        let output = try factory.make(source: source, preferred: truehd)
        try output.start()
        let flags = try #require(hardware.stream(100)?.format.mFormatFlags)
        #expect(flags & kAudioFormatFlagIsNonMixable != 0)
        hardware.state.withLock { $0.streams[100]?.format = mixable }
        hardware.notify()
        #expect(source.formatChanges.load(ordering: .relaxed) == 1, "Back to mixable ends the claim")
        output.stop()
        #expect(hardware.stream(100)?.format.isSameFormat(as: mixable) == true)
        #expect(hardware.changes == ["hog 10 4242", "format 100 'lpcm'", "start 10", "stop 10", "format 100 'lpcm'", "hog 10 -1"])
    }

    @Test("A failed format change or IO start leaves the device as it was")
    func failedStartRestores() throws {
        let source = BurstSource()
        let output = try makeOutput(source)
        hardware.state.withLock { $0.failsFormat = true }
        #expect(throws: ExclusiveOutputError.self) { try output.start() }
        expectUntouched()
        hardware.state.withLock { $0.failsIO = true }
        #expect(throws: ExclusiveOutputError.self) { try output.start() }
        expectUntouched()
        #expect(source.formatChanges.load(ordering: .relaxed) == 0, "The device still takes the bursts")
        hardware.state.withLock { $0.failsIO = false }
        try output.start()
        #expect(hardware.isRunning)
    }

    @Test("Another process holding the device fails the start, changes nothing, and is reported")
    func hoggedByOther() throws {
        let source = BurstSource()
        let output = try makeOutput(source)
        hardware.state.withLock { $0.devices[10]?.hogMode = FakeAudioHardware.otherPID }
        #expect(throws: ExclusiveOutputError.hogged(by: FakeAudioHardware.otherPID)) { try output.start() }
        #expect(hardware.changes.isEmpty)
        #expect(source.formatChanges.load(ordering: .relaxed) == 1)
    }

    @Test("A default device that no longer takes the bursts fails the start and is reported, so the core decodes instead")
    func deviceChangedWhileStopped() throws {
        let source = BurstSource()
        let output = try makeOutput(source)
        hardware.state.withLock { $0.defaultDevice = 20 }
        #expect(throws: ExclusiveOutputError.unsupported(Self.ac3)) { try output.start() }
        #expect(hardware.changes.isEmpty)
        #expect(source.formatChanges.load(ordering: .relaxed) == 1)
    }

    @Test("Each start claims the default device of the moment; the previous one is put back at stop")
    func restartsOnNewDevice() throws {
        hardware.state.withLock { state in
            state.devices[30] = FakeAudioHardware.Device(streams: [300])
            state.streams[300] = FakeAudioHardware.Stream(available: [.ac3(48_000)], format: Self.pcm)
        }
        let output = try makeOutput()
        try output.start()
        output.stop()
        hardware.state.withLock { $0.defaultDevice = 30 }
        try output.start()
        expectUntouchedExceptClaims()
        #expect(hardware.device(30).hogMode == FakeAudioHardware.ownPID)
        #expect(claims.devices == [30])
        output.stop()
        #expect(hardware.device(30).hogMode == -1)
    }

    /// `expectUntouched` while another device is claimed.
    func expectUntouchedExceptClaims() {
        let device = hardware.device(10)
        #expect(device.hogMode == -1)
        #expect(device.mixing == true)
        #expect(hardware.stream(100)?.format.isSameFormat(as: Self.pcm) == true)
    }

    @Test("Releasing the last reference while started puts the device back")
    func deinitRestores() throws {
        try makeOutput().start()
        expectUntouched()
    }

    @Test("Releasing every claim, as deactivating the module does, stops the output and puts the device back")
    func releaseAll() throws {
        let output = try makeOutput()
        try output.start()
        claims.releaseAll()
        expectUntouched()
        try output.start()
        #expect(hardware.isRunning, "Starts again afterwards")
    }

    @Test("Two outputs never claim one device")
    func oneOutputPerDevice() throws {
        let first = try makeOutput()
        let second = try makeOutput()
        try first.start()
        #expect(throws: ExclusiveOutputError.claimed(10)) { try second.start() }
        #expect(hardware.device(10).hogMode == FakeAudioHardware.ownPID, "The first keeps it")
        first.stop()
        try second.start()
        #expect(hardware.isRunning)
    }

    @Test("A claim this process left behind is taken over and released")
    func leftoverHogMode() throws {
        hardware.state.withLock { $0.devices[10]?.hogMode = FakeAudioHardware.ownPID }
        let output = try makeOutput()
        try output.start()
        output.stop()
        #expect(hardware.device(10).hogMode == -1)
    }

    // MARK: Changes while started

    enum Change: CaseIterable, Sendable {
        case defaultDevice, hogMode, format, deviceGone
    }

    @Test("A change that ends the claim is reported; the output's own changes are not", arguments: Change.allCases)
    func reportsLostClaim(_ change: Change) throws {
        let source = BurstSource()
        let output = try makeOutput(source)
        try output.start()
        hardware.notify()
        #expect(source.formatChanges.load(ordering: .relaxed) == 0)
        hardware.state.withLock { state in
            switch change {
            case .defaultDevice: state.defaultDevice = 20
            case .hogMode: state.devices[10]?.hogMode = FakeAudioHardware.otherPID
            case .format: state.streams[100]?.format = Self.pcm
            case .deviceGone: state.devices[10]?.isAlive = false
            }
        }
        hardware.notify()
        #expect(source.formatChanges.load(ordering: .relaxed) == 1)
        output.stop()
        hardware.notify()
        #expect(source.formatChanges.load(ordering: .relaxed) == 1, "No listener after stop")
    }

    // MARK: Render

    @Test("IO writes each burst sample back as its 16-bit word, unaltered")
    func writesWords() throws {
        let words: [Int16] = [.min, -1, 0, 1, 0x72, -0x078E, 0x4E1F, .max]
        let source = BurstSource(words: words)
        let output = try makeOutput(source)
        try output.start()
        let buffers = hardware.run(frames: 256)
        #expect(buffers == [source.expected(512)])
    }

    @Test("Only the claimed stream's buffer carries bursts; the others are silent")
    func silencesOtherStreams() throws {
        hardware.state.withLock { state in
            state.devices[10]?.streams = [99, 100]
            state.streams[99] = FakeAudioHardware.Stream(available: [.pcmFloat(48_000)], format: Self.pcm)
        }
        let source = BurstSource()
        let output = try makeOutput(source)
        try output.start()
        let buffers = hardware.run(frames: 64, streams: 2)
        #expect(buffers.first == Array(repeating: 0, count: 128))
        #expect(buffers.last == source.expected(128))
    }

    @Test("Buffers longer than the scratch are pulled in parts, timed in order; a skipped output time is lost from the source")
    func timestamps() throws {
        let source = BurstSource()
        let output = try makeOutput(source)
        try output.start()
        let frames = ExclusiveRenderState.scratchFrames + 512
        let buffers = hardware.run(frames: frames, sampleTime: 0)
        #expect(buffers == [source.expected(frames * 2)])
        _ = hardware.run(frames: 512, sampleTime: Double(frames + 100))
        let pulls = source.pulls.withLock { $0 }
        #expect(pulls.map(\.frames) == [ExclusiveRenderState.scratchFrames, 512, 512])
        #expect(pulls.map(\.timestamp.sampleTime) == [0, Int64(ExclusiveRenderState.scratchFrames), Int64(frames + 100)])
        let first = try #require(pulls.first?.timestamp)
        #expect(first.latency == 5_000_000)
        #expect(first.hostTime == HostTime(machAbsoluteTime: 1_000_000))
        #expect(pulls[1].timestamp.latency == 5_000_000 + Self.ac3.nanoseconds(forFrames: Int64(ExclusiveRenderState.scratchFrames)))
    }

    @Test("Samples no packer writes are clamped, and NaN does not trap")
    func clampsWords() {
        let samples: [Float] = [1, 2, -1, -2, .infinity, -.infinity, .nan, 0.5]
        var words = [Int16](repeating: 0, count: samples.count)
        words.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            ExclusiveRenderState.words(from: samples, count: samples.count, into: base)
        }
        #expect(words == [.max, .max, .min, .min, .max, .min, .min, 16_384])
    }

    // MARK: Module

    @Test("Activation registers the passthrough output")
    @MainActor
    func activationRegisters() throws {
        let registrar = RecordingComponentRegistrar()
        try CoreAudioModule().activate(registrar.context)
        #expect(registrar.audioOutputs.map(\.id) == ["coreaudio"])
    }
}
