import FlowMedia
import FlowModuleAPI

/// Demux thread: routes packets into the rings of the tracks that play, and each generation's end marker into the video
/// and audio rings. A packet that finds its ring full waits here for room.
///
/// Subtitle tracks go into slots, each routed separately: a slot's ring counts only when full, and switching it re-reads
/// from the playback position without a new generation, skipping the video and audio packets read before
/// (docs/architecture/subtitles.md#track-selection).
final class PacketRouter {
    /// Video and audio rings.
    let queues: [PacketQueue]
    // Unchecked below: only the Demux thread touches them, and a dynamic check would cost every packet.
    /// One ring per subtitle slot; `nil` while the slot plays nothing.
    @exclusivity(unchecked) private var subtitles: [PacketQueue?]
    private(set) var generation: Generation = SeekEpoch.initial.generation
    @exclusivity(unchecked) private var pending: (queue: PacketQueue, slot: PacketEntry)?
    /// The stream ended in this generation.
    private(set) var atEnd = false
    private var endPending: [Bool]
    /// The generation's end marker is in the ring; a re-read reaching the end again must not repeat it.
    private var endPushed: [Bool]
    /// Timestamp of the last packet read per ring in this generation, for skipping what a re-read reads again.
    @exclusivity(unchecked) private var lastRead: [MediaTime?]
    /// Set by a re-read: packets at or before it were already read; cleared at the first later one.
    @exclusivity(unchecked) private var skipThrough: [MediaTime?]
    /// Set by a generation that starts without a seek: packets before the ring's next keyframe cannot be decoded.
    @exclusivity(unchecked) private var awaitsKeyframe: [Bool]

    init(queues: [PacketQueue], subtitles: [PacketQueue?]) {
        self.queues = queues
        self.subtitles = subtitles
        // Separate buffers: a shared one would be copied on the Demux thread at the first write.
        endPending = Array(repeating: false, count: queues.count)
        endPushed = Array(repeating: false, count: queues.count)
        lastRead = Array(repeating: nil, count: queues.count)
        skipThrough = Array(repeating: nil, count: queues.count)
        awaitsKeyframe = Array(repeating: false, count: queues.count)
    }

    /// The tracks to read.
    var enabledTracks: Set<Int> {
        var tracks = Set(queues.map(\.trackIndex))
        for case let queue? in subtitles { tracks.insert(queue.trackIndex) }
        return tracks
    }

    var hasPending: Bool { pending != nil }

    // MARK: Packets

    /// Stamps `packet` with the generation and pushes it into its track's ring, or keeps it pending if the ring is full.
    /// Drops packets of tracks without a ring, and those a re-read reads again.
    @inline(__always)
    func route(_ packet: Packet) {
        var packet = packet
        packet.generation = generation.rawValue
        let queue: PacketQueue
        if let index = queues.firstIndex(where: { $0.trackIndex == packet.trackIndex }) {
            let time = packet.dts ?? packet.pts
            if let skip = skipThrough[index] {
                // Without a timestamp it cannot be told apart from a packet read before the re-read.
                guard let time, time > skip else { return }
                skipThrough[index] = nil
            }
            if awaitsKeyframe[index] {
                guard packet.isKeyframe else { return }
                awaitsKeyframe[index] = false
            }
            lastRead[index] = time
            queue = queues[index]
        } else if let subtitle = subtitleQueue(for: packet.trackIndex) {
            queue = subtitle
        } else {
            return
        }
        if !queue.push(.packet(packet)) {
            pending = (queue, .packet(packet))
        }
    }

    /// Pushes the pending packet; `false` while its ring is still full.
    func pushPending() -> Bool {
        guard let (queue, slot) = pending else { return true }
        guard queue.push(slot) else { return false }
        pending = nil
        return true
    }

    /// End of stream: every ring of the generation gets its end marker, as room allows.
    func finishStream() {
        atEnd = true
        if let (queue, _) = pending, isSubtitle(queue) { pending = nil }
        for index in endPending.indices where !endPushed[index] { endPending[index] = true }
        _ = pushEnds()
    }

    /// Pushes outstanding end markers; `true` if none remain.
    @discardableResult
    func pushEnds() -> Bool {
        var done = true
        for (index, queue) in queues.enumerated() where endPending[index] {
            if queue.push(.end(generation)) {
                endPending[index] = false
                endPushed[index] = true
            } else {
                done = false
            }
        }
        return done
    }

    /// An end marker is outstanding and its ring has room.
    var canPushEnds: Bool {
        endPending.contains(true) && queues.contains { $0.ring.count < $0.ring.capacity }
    }

    /// Every track has `readahead` packets queued, or one ring is full (bounds memory on badly interleaved files).
    /// Subtitle rings count only when full: their packets are sparse.
    func isSaturated(readahead: Int) -> Bool {
        for case let subtitle? in subtitles where subtitle.ring.count >= subtitle.ring.capacity { return true }
        var allFilled = true
        for queue in queues {
            let count = queue.ring.count
            if count >= queue.ring.capacity { return true }
            if count < readahead { allFilled = false }
        }
        return allFilled
    }

    // MARK: Seeks and routes

    /// After a seek: packets from now on are `generation`'s, and nothing read before is pending. `fromKeyframes` without a
    /// seek (unseekable media): each ring starts at its next keyframe.
    func begin(_ generation: Generation, fromKeyframes: Bool = false) {
        self.generation = generation
        pending = nil
        atEnd = false
        for index in queues.indices {
            endPending[index] = false
            endPushed[index] = false
            lastRead[index] = nil
            skipThrough[index] = nil
            awaitsKeyframe[index] = fromKeyframes
        }
    }

    /// Routes subtitle slot `slot` to `queue` (`nil`: none); a packet pending for the old ring is dropped.
    func setSubtitle(_ queue: PacketQueue?, slot: Int) {
        if let old = subtitles[slot], let (pendingQueue, _) = pending, pendingQueue === old { pending = nil }
        subtitles[slot] = queue
    }

    /// Where a re-read for a new subtitle track starts: `refresh`, or the earliest time a ring has read to if earlier.
    func rereadTarget(from refresh: MediaTime) -> MediaTime {
        var target = refresh
        for case let time? in lastRead { target = min(target, time) }
        return target
    }

    /// The demuxer re-reads from `rereadTarget`: packets up to what each ring has read are dropped again. A pending
    /// packet was read already; it stays, and the re-read skips through it.
    func beginReread() {
        skipThrough = lastRead
        atEnd = false
    }

    /// A demuxer error: nothing more is pushed.
    func dropPending() {
        pending = nil
    }

    private func subtitleQueue(for track: Int) -> PacketQueue? {
        for case let queue? in subtitles where queue.trackIndex == track { return queue }
        return nil
    }

    private func isSubtitle(_ queue: PacketQueue) -> Bool {
        subtitles.contains { $0 === queue }
    }
}
