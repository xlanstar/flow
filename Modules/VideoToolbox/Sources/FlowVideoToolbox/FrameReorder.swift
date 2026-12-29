import CoreMedia
import FlowMedia
import FlowModuleAPI
import Synchronization
import VideoToolbox

/// Receives VideoToolbox output callbacks and pushes frames to the sink in display order with increasing PTS
/// (docs/architecture/engine.md#decoding).
///
/// Temporal processing asks VideoToolbox for display order, but HEVC output still follows decode order (measured), and
/// container PTS may be missing or wrong (e.g. PTS = DTS with B-frames). The decode thread announces each packet's
/// `DisplayOrder` from its POC. Frames of an earlier epoch are complete; in the latest epoch the first frame is final
/// once more than `reorderDepth` frames wait, since no later picture precedes that many in display order (the DPB's
/// bumping). PTS is then repaired as mpv's `crazy_video_pts_stuff` does.
///
/// Threads: `announce`/`cancel` on the Video decode thread; `receive` on VideoToolbox's callback thread (one at a time);
/// `finish`/`reset` on the Video decode thread only after `VTDecompressionSessionWaitForAsynchronousFrames`, when no
/// callback can run.
// @unchecked: the state below `submissions` belongs to whichever thread is active per the rules above.
final class FrameReorder: @unchecked Sendable {
    // Fields here and in `Slot` are ordered to pack: `sequence` fills `order`'s tail padding, `fields` `pts`'s (stride 48
    // and 56, not 56 and 64).
    private enum Submission {
        case submitted(order: DisplayOrder, sequence: UInt32, pts: MediaTime?, fields: FrameFields, dts: MediaTime?)
        /// `VTDecompressionSessionDecodeFrame` failed; no callback may follow.
        case cancelled(UInt32)
    }

    private enum State {
        case outstanding
        case decoded(CVImageBuffer, duration: MediaTime, generation: UInt32)
        /// No image: dropped, failed, cancelled, or decoded as a reference only.
        case dropped
    }

    private struct Slot {
        let order: DisplayOrder
        let sequence: UInt32
        let pts: MediaTime?
        let fields: FrameFields
        var state = State.outstanding
    }

    /// Frames are dropped instead of pushed (during `flush`).
    let discarding = Atomic<Bool>(false)
    /// First non-recoverable callback status; 0 if none.
    let failure = Atomic<Int32>(0)
    /// Frames submitted to VideoToolbox without a callback yet; held frames are not in it. The decode thread adds
    /// before submitting; `receive` subtracts after its pushes, so the core never misses a frame in both places.
    let inFlight = Atomic<Int>(0)

    private let sink: any FrameSink
    private let color: ColorInfo
    private let geometry: FrameGeometry
    private let reorderDepth: Int
    /// For frames without a duration before any frame had one.
    private let defaultDuration: MediaTime
    private let submissions = SPSCRing<Submission>(capacity: FrameReorder.capacity)
    // Unchecked below: each belongs to one thread at a time (see above), and a dynamic check would cost every frame.
    /// Last duration VideoToolbox reported: in the stream's timescale and follows variable frame rates.
    @exclusivity(unchecked) private var lastDuration: MediaTime?
    /// Submitted frames not yet pushed or skipped, in display order; at most `capacity`.
    @exclusivity(unchecked) private var slots: [Slot] = []
    /// DTS of submitted packets in decode order; each frame leaving `slots` takes the first, as libavcodec gives the
    /// frame it outputs the DTS of the packet just decoded. As many as `slots`.
    @exclusivity(unchecked) private var decodeTimes: [MediaTime?] = []
    @exclusivity(unchecked) private var latestEpoch: Int?
    @exclusivity(unchecked) private var timing = Timing()
    /// Frames passed to the sink.
    @exclusivity(unchecked) private var pushes = 0

    /// Frames VideoToolbox can hold: decoder queue plus reorder delay, with margin.
    static let capacity = 64

    /// - Parameter reorderDepth: frames that may precede a picture in decode order and follow it in display order.
    init(sink: any FrameSink, color: ColorInfo, geometry: FrameGeometry, defaultDuration: MediaTime, reorderDepth: Int) {
        self.sink = sink
        self.color = color
        self.geometry = geometry
        self.defaultDuration = defaultDuration
        self.reorderDepth = reorderDepth
        slots.reserveCapacity(Self.capacity)
        decodeTimes.reserveCapacity(Self.capacity)
    }

    // MARK: Frame refcon

    /// Low 32 bits carry the generation; above them the sequence, with bit 63 set so the refcon is never null.
    static func refcon(generation: UInt32, sequence: UInt32) -> UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: UInt(generation) | UInt(sequence & sequenceMask | 1 << 31) << 32)
    }

    static func decode(refcon: UnsafeMutableRawPointer?) -> (generation: UInt32, sequence: UInt32) {
        let bits = UInt(bitPattern: refcon)
        return (UInt32(truncatingIfNeeded: bits), UInt32(truncatingIfNeeded: bits >> 32) & sequenceMask)
    }

    /// Sequences wrap within 31 bits.
    static let sequenceMask: UInt32 = 0x7FFF_FFFF

    // MARK: Video decode thread

    /// Before `VTDecompressionSessionDecodeFrame`, in decode order; `false` if the ring is full (wait for frames, then retry).
    func announce(sequence: UInt32, order: DisplayOrder, fields: FrameFields, pts: MediaTime?, dts: MediaTime?) -> Bool {
        submissions.push(.submitted(order: order, sequence: sequence, pts: pts, fields: fields, dts: dts))
    }

    /// After a failed `VTDecompressionSessionDecodeFrame`.
    func cancel(sequence: UInt32) {
        _ = submissions.push(.cancelled(sequence))
    }

    /// After waiting for asynchronous frames at end of stream: pushes what is left.
    func finish() {
        collectSubmissions()
        while !slots.isEmpty {
            emit()
        }
        decodeTimes.removeAll(keepingCapacity: true)
        latestEpoch = nil
    }

    /// After waiting for asynchronous frames during `flush`: drops everything.
    func reset() {
        collectSubmissions()
        slots.removeAll(keepingCapacity: true)
        decodeTimes.removeAll(keepingCapacity: true)
        latestEpoch = nil
        timing = Timing()
    }

    // MARK: Callback thread

    // swiftlint:disable:next function_parameter_count - Mirrors VTDecompressionOutputCallback.
    func receive(status: OSStatus, flags: VTDecodeInfoFlags, image: CVImageBuffer?, duration: CMTime, generation: UInt32, sequence: UInt32) {
        let pushesBefore = pushes
        defer {
            inFlight.wrappingSubtract(1, ordering: .releasing)
            // Without a push the core's count went down, which may reopen its high water.
            if pushes == pushesBefore { sink.framesInFlightDidDecrease() }
        }
        collectSubmissions()
        if status != noErr, !Self.isRecoverable(status) {
            _ = failure.compareExchange(expected: 0, desired: status, ordering: .relaxed)
        }
        // Packets without a duration (e.g. a last sample with stts delta 0) reuse the previous frame's.
        let reported = MediaTime(duration).flatMap { $0 > .zero ? $0 : nil }
        if let reported { lastDuration = reported }
        if let index = slots.firstIndex(where: { $0.sequence == sequence }) {
            if status == noErr, let image, !flags.contains(.frameDropped), !discarding.load(ordering: .acquiring) {
                slots[index].state = .decoded(image, duration: reported ?? lastDuration ?? defaultDuration, generation: generation)
            } else {
                slots[index].state = .dropped
            }
        }
        emitReady()
    }

    /// Bad or missing-reference data costs one frame, not the stream (e.g. open-GOP leading pictures after a seek).
    private static func isRecoverable(_ status: OSStatus) -> Bool {
        status == kVTVideoDecoderBadDataErr || status == kVTVideoDecoderReferenceMissingErr
    }

    // MARK: Ordering

    private func collectSubmissions() {
        while let submission = submissions.pop() {
            switch submission {
            case .submitted(let order, let sequence, let pts, let fields, let dts):
                if slots.count == Self.capacity {
                    // A frame never came back; keep going rather than grow without bound.
                    if case .outstanding = slots[0].state { slots[0].state = .dropped }
                    emit()
                }
                if latestEpoch.map({ order.epoch > $0 }) ?? true { latestEpoch = order.epoch }
                if timing.base == nil { timing.base = pts ?? dts }
                // After equal orders, so ties keep decode order.
                let index = slots.firstIndex { $0.order > order } ?? slots.endIndex
                slots.insert(Slot(order: order, sequence: sequence, pts: pts, fields: fields), at: index)
                decodeTimes.append(dts)
            case .cancelled(let sequence):
                if let index = slots.firstIndex(where: { $0.sequence == sequence }) { slots[index].state = .dropped }
            }
        }
    }

    /// Emits frames no later submission can precede.
    private func emitReady() {
        while let first = slots.first {
            if case .outstanding = first.state { return }
            guard let latestEpoch, first.order.epoch < latestEpoch || slots.count > reorderDepth else { return }
            emit()
        }
    }

    /// Takes the first slot and its DTS; pushes it unless it has no image. At end of stream, an outstanding slot never
    /// came back and counts as dropped.
    private func emit() {
        let slot = slots.removeFirst()
        let dts = decodeTimes.isEmpty ? nil : decodeTimes.removeFirst()
        guard case .decoded(let image, let duration, let generation) = slot.state else { return }
        let pts = presentationTime(slot, dts: dts, duration: duration)
        push(VideoFrame(
            pixelBuffer: image, pts: pts, duration: duration, color: color, geometry: geometry, generation: generation, fields: slot.fields
        ))
    }

    private func push(_ frame: VideoFrame) {
        guard !discarding.load(ordering: .acquiring) else { return }
        pushes &+= 1
        sink.push(frame)
    }

    // MARK: Timestamps

    /// mpv's `crazy_video_pts_stuff` state since the last flush.
    private struct Timing {
        /// PTS and DTS of the last pushed frame's packet.
        var lastPTS: MediaTime?
        var lastDTS: MediaTime?
        var ptsProblems = 0
        var dtsProblems = 0
        /// Last pushed frame's time and duration.
        var previous: (pts: MediaTime, duration: MediaTime)?
        /// First timestamp submitted, for streams with none until the first frame.
        var base: MediaTime?
    }

    /// The packet's PTS, or the DTS once PTS has been out of order more often than DTS (mpv). Without either, or when the
    /// result would not increase, the previous frame's PTS plus its duration.
    private func presentationTime(_ slot: Slot, dts: MediaTime?, duration: MediaTime) -> MediaTime {
        if let pts = slot.pts {
            // A frame later in display order with an earlier PTS (e.g. PTS = DTS with B-frames) shows the problem before
            // that frame is pushed with a PTS too large to fix.
            let laterIsEarlier = slots.contains { $0.order.epoch == slot.order.epoch && $0.pts.map { $0 < pts } ?? false }
            if timing.lastPTS.map({ pts < $0 }) ?? false || laterIsEarlier { timing.ptsProblems += 1 }
            timing.lastPTS = pts
        }
        if let dts {
            if timing.lastDTS.map({ dts <= $0 }) ?? false { timing.dtsProblems += 1 }
            timing.lastDTS = dts
        }
        let candidate = slot.pts != nil && timing.ptsProblems <= timing.dtsProblems ? slot.pts : dts
        let time: MediaTime = if let previous = timing.previous, candidate.map({ $0 <= previous.pts }) ?? true {
            previous.pts + previous.duration
        } else {
            candidate ?? timing.base ?? .zero
        }
        timing.previous = (time, duration)
        return time
    }
}

extension MediaTime {
    /// `nil` for invalid or non-numeric times.
    init?(_ time: CMTime) {
        guard time.isNumeric, time.timescale > 0 else { return nil }
        self.init(value: time.value, timescale: time.timescale)
    }

    var cmTime: CMTime { CMTime(value: value, timescale: timescale) }
}
