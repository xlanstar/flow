@_spi(Benchmark) @testable import FlowEngine
import CoreVideo
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import FlowTestSupport
import Foundation
import Synchronization
import Testing

/// A `SyncController` that runs a hook just before each display write (`displayTick`, also behind `displayLocked`), to
/// interleave another thread's write between the display's decision and its write.
final class HookedSyncController: SyncController, @unchecked Sendable {
    private var hook: (() -> Bool)?

    override func displayTick(rate: Double, since version: ClockVersion) -> ClockVersion? {
        if let run = hook, run() { hook = nil }
        return super.displayTick(rate: rate, since: version)
    }

    /// Runs `body` before each later display write until it returns `true`.
    func onDisplayWrite(_ body: @escaping () -> Bool) {
        hook = body
    }
}

/// A `RenderLoop` paced at a cadence on a simulated display, with audio from an `AudioRenderer` on a simulated 48 kHz
/// device whose clock runs `deviceOffset` fast, all on a virtual host clock: minutes of playback take no real time.
///
/// Refresh slot `s` is at `origin + s × refreshPeriod`; a callback at slot `s` presents at slot `s + 1`. Callbacks come
/// every `callbackSlots` slots, except where `skips` says, and only while the loop keeps vsync on, as a display link
/// paused while idle. At a playback rate other than 1, the output pulls through a time-stretcher as `FlowAVAudio` does:
/// chunks of source frames, each heard where the stretcher's backlog plays out.
final class DisplaySyncHarness {
    struct Shown {
        var slot: Int64
        var pts: Int64
        /// The clock when the image appears.
        var clock: Int64
    }

    /// A run of vsyncs showing one frame.
    struct Span {
        var pts: Int64
        var slot: Int64
        var slots: Int64
        /// Clock at the first vsync.
        var clock: Int64
    }

    static let audioFrames = 512
    static let outputLatency: Int64 = 10_000_000
    /// Source frames per time-stretcher pull, and the stretcher's own latency.
    static let stretchChunk = 1024
    static let stretchLatency: Int64 = 40_000_000

    let host = ManualHostClock()
    let shared: PlaybackAtomics
    let queue = FrameQueue(capacity: 64)
    let pipeline = CountingPipeline()
    let presenter = SwitchPresenter()
    let latency = PresentationLatencyEstimator()
    let sync: HookedSyncController
    let loop: RenderLoop
    private(set) var renderer: AudioRenderer?
    private var pcm: PCMBuffer?
    private let buffer: CVPixelBuffer

    var frameRate: FrameRate
    /// Soft telecine's field grid: frames last 3 and 2 of its ticks in turn, and pacing follows it.
    let timeGrid: FrameRate?
    var refreshPeriod: Double
    var callbackSlots: Int64
    /// Slots without a callback.
    var skips: (Int64) -> Bool = { _ in false }
    /// Nanoseconds added to slot `s`'s presentation time.
    var jitter: (Int64) -> Int64 = { _ in 0 }
    /// The presenter's latency sample for slot `s`, if it reports one.
    var latencySample: ((Int64) -> Int64)?
    var feedsVideo = true
    var feedsAudio = true
    var generation: UInt32 = 1
    /// Frames already queued after this one.
    private var nextFrame: Int64 = 0
    private var origin: Double
    private(set) var nextSlot: Int64 = 0
    private var audioCallbacks: Int64 = 0
    private var audioOrigin: Double
    private var audioPeriod: Double
    private let deviceOffset: Double
    /// The output's running count of frames pulled from the source.
    private var sourceTime: Int64 = 0
    /// Playback rate the output time-stretches by; source frames pulled but not yet heard.
    private let stretchRate: Double
    private var stretchBacklog = 0.0
    /// Media of the next samples written.
    private var audioMedia: Int64 = 0

    private(set) var shown: [Shown] = []
    /// Slot of the first locked vsync.
    private(set) var lockedSlot: Int64?
    /// Largest error of the audio heard against the clock while following, after `lockedSlot`.
    private(set) var worstAudioError: Double = 0
    private(set) var followedCallbacks = 0
    /// Clock writes during audio callbacks that followed the display: there should be none.
    private(set) var writesWhileFollowing: UInt64 = 0
    /// Clock writes during audio callbacks.
    private(set) var audioWrites: UInt64 = 0
    /// Vsyncs after `lockedSlot` that were not locked.
    private(set) var unlockedVsyncs = 0
    /// The clock's slowest and fastest rate after `lockedSlot`, and its rate at each vsync then.
    private(set) var rates = (low: Double.infinity, high: 0.0)
    private(set) var rateHistory: [(time: Double, rate: Double)] = []

    /// - Parameters:
    ///   - refreshRate: The display's top rate, which the cadence counts.
    ///   - speed: The display runs this much faster than `refreshRate` says.
    ///   - phase: Host nanoseconds from the clock's start to slot 0.
    ///   - statistics: The session's, which outlive a media.
    init(
        frameRate: FrameRate,
        timeGrid: FrameRate? = nil,
        refreshRate: Double,
        callbackSlots: Int64 = 1,
        audio: Bool = false,
        deviceOffset: Double = 50e-6,
        speed: Double = 1,
        phase: Double = 3_100_000,
        passthrough: Bool = false,
        rate: Double = 1,
        sampleRate: Int = 48_000,
        statistics: PlaybackStatistics = PlaybackStatistics()
    ) throws {
        shared = PlaybackAtomics(statistics: statistics)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        self.buffer = try #require(buffer)
        self.frameRate = frameRate
        self.timeGrid = timeGrid
        self.callbackSlots = callbackSlots
        refreshPeriod = 1e9 / refreshRate / speed
        origin = Double(host.now().nanoseconds) + phase
        audioOrigin = Double(host.now().nanoseconds) + 1_234_567
        self.deviceOffset = deviceOffset
        audioPeriod = Double(Self.audioFrames) * 1e9 / (Double(sampleRate) * (1 + deviceOffset))
        stretchRate = rate
        shared.setTracks(video: true, audio: audio)
        sync = HookedSyncController(clock: PlaybackClock(hostClock: host), shared: shared)
        sync.hold(at: 0)
        sync.setRate(rate)
        loop = RenderLoop(sync: sync, shared: shared, queue: queue, presenter: presenter, latency: latency, frameRate: frameRate.perSecond)
        if audio { installRenderer(sampleRate: sampleRate, passthrough: passthrough) }
        loop.setPipeline(pipeline)
        loop.setCadence(Self.cadence(timeGrid ?? frameRate, refreshRate: refreshRate, rate: rate))
        topUpVideo()
        shared.videoFirstPTS.store(0, ordering: .relaxed)
        shared.videoReady.set(1)
        play()
    }

    private func installRenderer(sampleRate: Int, passthrough: Bool) {
        let format = PCMFormat(sampleRate: sampleRate, channelCount: 2, passthrough: passthrough ? .ac3 : nil)
        let pcm = PCMBuffer(format: format, capacityFrames: 16_384, lowWaterFrames: 0, producerWakeup: Wakeup())
        self.pcm = pcm
        let renderer = AudioRenderer(pcm: pcm, shared: shared, sync: sync)
        AudioSourceProxy {}.install(renderer, channelCount: 2, .beforeFirstStart)
        self.renderer = renderer
    }

    /// The output changes format, as `AudioTrackPlayback.updateFormat` does: a new renderer on a new ring, whose audio
    /// continues from what is heard now, on a device of `sampleRate`.
    func replaceRenderer(sampleRate: Int, passthrough: Bool = false) {
        installRenderer(sampleRate: sampleRate, passthrough: passthrough)
        audioMedia = sync.clock.media(at: now.advanced(by: Self.outputLatency))
        audioOrigin = Double(now.nanoseconds) + 1_000_000
        audioCallbacks = 0
        audioPeriod = Double(Self.audioFrames) * 1e9 / (Double(sampleRate) * (1 + deviceOffset))
    }

    /// As the session does: the clock runs, and vsync starts again.
    func play() {
        sync.play()
        loop.activate()
    }

    func pause() {
        sync.pause()
    }

    deinit {
        loop.detach()
    }

    static func cadence(_ frameRate: FrameRate, refreshRate: Double, rate: Double = 1) -> DisplayCadence? {
        FramePacing.plan(frameRate: frameRate, rate: rate, refreshRates: 24...refreshRate, sync: .displayResample).cadence
    }

    var now: HostTime { host.now() }
    var isLocked: Bool { shared.displaySyncStatistics().isLocked }
    var clockWrites: UInt64 { sync.clock.currentVersion.rawValue }
    var statistics: PlayerStatistics.Playback { shared.statistics.snapshot() }
    var audioDrained: Bool { shared.audioDrained.isSet(for: Generation(generation)) }
    var videoDrained: Bool { shared.videoDrained.isSet(for: Generation(generation)) }
    var passthroughPublished: Bool { shared.audioPassthrough.load(ordering: .relaxed) }
    var isFollowing: Bool { renderer?.follower?.isFollowing ?? false }

    func frameDuration(_ index: Int64) -> MediaTime {
        MediaTime(value: index * Int64(frameRate.denominator), timescale: frameRate.numerator)
    }

    /// Frame `index`'s PTS: on `frameRate`, or after (5 × `index` + 1) / 2 ticks of `timeGrid` (3, 2, 3, 2, ...).
    func frameTime(_ index: Int64) -> MediaTime {
        guard let timeGrid else { return frameDuration(index) }
        return MediaTime(value: (5 * index + 1) / 2 * Int64(timeGrid.denominator), timescale: timeGrid.numerator)
    }

    /// Runs vsyncs and audio callbacks in host time order for `seconds`, or until `stop` holds after one.
    func run(for seconds: Double, until stop: (() -> Bool)? = nil) {
        let end = Double(now.nanoseconds) + seconds * 1e9
        while true {
            let vsync = origin + Double(nextSlot) * refreshPeriod
            let audio = renderer == nil ? .infinity : audioOrigin + Double(audioCallbacks) * audioPeriod
            let next = min(vsync, audio)
            guard next <= end else { break }
            if audio <= vsync {
                audioCallback(at: audio)
            } else if presenter.isActive {
                self.vsync(at: vsync)
            } else {
                nextSlot += callbackSlots
                continue
            }
            if let stop, stop() { return }
        }
        host.set(HostTime(nanoseconds: UInt64(end)))
    }

    /// Runs until locked, at most `seconds`; returns whether it locked.
    @discardableResult
    func runUntilLocked(within seconds: Double = 10) -> Bool {
        run(for: seconds) { self.isLocked }
        return isLocked
    }

    private func vsync(at time: Double) {
        host.set(HostTime(nanoseconds: UInt64(time)))
        let slot = nextSlot
        let presentation = HostTime(nanoseconds: UInt64(origin + Double(slot + 1) * refreshPeriod)).advanced(by: jitter(slot))
        if let latencySample {
            latency.record(expected: presentation, presented: presentation.advanced(by: latencySample(slot)))
        }
        loop.vsync(VSyncTiming(targetTime: now, presentationTime: presentation, interval: Int64(refreshPeriod * Double(callbackSlots))))
        let pts = pipeline.lastPTS.load(ordering: .relaxed)
        shown.append(Shown(slot: slot, pts: pts, clock: sync.clock.media(at: presentation.advanced(by: latency.value))))
        if lockedSlot == nil, isLocked { lockedSlot = slot }
        if lockedSlot != nil {
            if !isLocked { unlockedVsyncs += 1 }
            let rate = sync.clock.anchor().rate
            rates = (min(rates.low, rate), max(rates.high, rate))
            rateHistory.append((time / 1e9, rate))
        }
        topUpVideo()
        repeat {
            nextSlot += callbackSlots
        } while skips(nextSlot)
    }

    private func audioCallback(at time: Double) {
        guard let renderer, let pcm else { return }
        host.set(HostTime(nanoseconds: UInt64(time)))
        if feedsAudio {
            let chunk = [Float](repeating: 0.1, count: 2048 * 2)
            while pcm.bufferedFrames < 8192 {
                chunk.withUnsafeBufferPointer { _ = pcm.write($0, media: audioMedia, generation: Generation(generation)) }
                audioMedia += pcm.format.nanoseconds(forFrames: 2048)
            }
        }
        let writes = clockWrites
        if stretchRate == 1 {
            pull(renderer, frames: Self.audioFrames, latency: Self.outputLatency)
        } else {
            let heard = Double(Self.audioFrames) * stretchRate
            while stretchBacklog < heard {
                let backlog = Int64(stretchBacklog / stretchRate * 1e9 / Double(pcm.format.sampleRate))
                pull(renderer, frames: Self.stretchChunk, latency: Self.outputLatency + Self.stretchLatency + backlog)
                stretchBacklog += Double(Self.stretchChunk)
            }
            stretchBacklog -= heard
        }
        audioCallbacks += 1
        audioWrites += clockWrites - writes
        if let follower = renderer.follower, follower.isFollowing {
            writesWhileFollowing += clockWrites - writes
            followedCallbacks += 1
            if lockedSlot != nil { worstAudioError = max(worstAudioError, abs(Double(follower.lastError))) }
        }
    }

    private func pull(_ renderer: AudioRenderer, frames: Int, latency: Int64) {
        var output = [Float](repeating: 0, count: frames * 2)
        let timestamp = AudioTimestamp(hostTime: now, sampleTime: sourceTime, latency: latency)
        output.withUnsafeMutableBufferPointer { buffer in
            // swiftlint:disable:next force_unwrapping - Non-empty array.
            _ = renderer.render(into: buffer.baseAddress!, frameCount: frames, timestamp: timestamp)
        }
        sourceTime += Int64(frames)
    }

    /// The display's grid moves by `nanoseconds` from the next slot on, as a display link that restarts does.
    func shiftGrid(by nanoseconds: Double) {
        origin += nanoseconds
    }

    /// The display's refresh period changes from the next slot on.
    func setRefreshPeriod(_ period: Double) {
        origin += Double(nextSlot) * (refreshPeriod - period)
        refreshPeriod = period
    }

    /// Vsync stalls for `seconds` (an occluded window): the fallback consumes frames meanwhile; vsync resumes on the grid.
    func stall(for seconds: Double) {
        let end = Double(now.nanoseconds) + seconds * 1e9
        var time = Double(now.nanoseconds)
        while time + Double(loop.stallInterval) < end {
            time += Double(loop.stallInterval)
            host.set(HostTime(nanoseconds: UInt64(time)))
            loop.catchUp()
            topUpVideo()
        }
        host.set(HostTime(nanoseconds: UInt64(end)))
        while origin + Double(nextSlot) * refreshPeriod < end {
            nextSlot += callbackSlots
        }
    }

    /// Clears the records after a lock, to measure from a later one.
    func forgetLock() {
        lockedSlot = nil
        unlockedVsyncs = 0
        rates = (.infinity, 0)
        rateHistory = []
        worstAudioError = 0
    }

    /// The audio written from now on is `nanoseconds` later in media than its samples: a gap in the stream.
    func gapAudio(by nanoseconds: Int64) {
        audioMedia += nanoseconds
    }

    /// The output skips `frames` frames once, as a device change does.
    func jumpSampleTime(by frames: Int64) {
        sourceTime += frames
    }

    private func topUpVideo() {
        guard feedsVideo else { return }
        while queue.count < 32 {
            _ = queue.push(VideoFrame(
                pixelBuffer: buffer, pts: frameTime(nextFrame), duration: frameTime(nextFrame + 1) - frameTime(nextFrame),
                color: .bt709, geometry: .identity, generation: generation
            ))
            nextFrame += 1
        }
    }

    /// Seeks to frame `index` as the control plane does: a new generation held at it, its frames and audio queued.
    func seek(toFrame index: Int64) {
        let target = frameTime(index).nanoseconds
        let next = shared.beginGeneration(seekingTo: target, landing: .exact)
        generation = next.rawValue
        sync.hold(at: target)
        nextFrame = index
        topUpVideo()
        shared.videoFirstPTS.store(target, ordering: .relaxed)
        shared.videoReady.set(next)
        audioMedia = target
        jumpSampleTime(by: 4096)
    }

    /// The video's end: no more frames, and every frame queued.
    func endVideo() {
        feedsVideo = false
        shared.videoEnded.set(Generation(generation))
    }

    /// The audio's end: no more samples, and an end mark.
    func endAudio() {
        feedsAudio = false
        _ = pcm?.writeEnd(generation: Generation(generation))
    }

    /// The largest change of the clock's rate within `seconds` since the lock.
    func steepestRateChange(within seconds: Double) -> Double {
        var steepest = 0.0
        var start = 0
        for (index, entry) in rateHistory.enumerated() {
            while entry.time - rateHistory[start].time > seconds {
                start += 1
            }
            for earlier in rateHistory[start..<index] {
                steepest = max(steepest, abs(entry.rate - earlier.rate))
            }
        }
        return steepest
    }

    /// Frames as shown from `slot` on, each with the slots until the next one.
    func spans(from slot: Int64 = 0) -> [Span] {
        var spans: [Span] = []
        for record in shown where record.slot >= slot {
            if let last = spans.last, last.pts == record.pts { continue }
            if let last = spans.indices.last { spans[last].slots = record.slot - spans[last].slot }
            spans.append(Span(pts: record.pts, slot: record.slot, slots: 0, clock: record.clock))
        }
        return Array(spans.dropLast())
    }

    /// The A/V offset of each frame shown whole: the midpoint of the clock while it showed against the midpoint of its
    /// own interval; positive is late.
    func offsets(from slot: Int64 = 0) -> [Double] {
        let spans = spans(from: slot)
        return zip(spans, spans.dropFirst()).dropLast().map { frame, next in
            Double(frame.clock + next.clock) / 2 - Double(frame.pts + next.pts) / 2
        }
    }
}
