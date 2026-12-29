public import FlowMedia

/// A `VideoDecoder`'s packet timing as its frames need it: each packet's facts under a sequence number the decoder carries
/// to the frame, and the output rule of docs/architecture/engine.md#core-protocols: display order, increasing PTS, and a duration.
///
/// Video decode thread only: no locks or allocation after `init`.
// A class: a struct's `InlineArray` read in a non-mutating method is copied whole (2.5 KB) to be addressed; an object's
// is read in place.
public final class PacketTimeline {
    /// A packet's facts, kept until its frame comes out.
    public struct Timing: Sendable {
        public var pts: MediaTime?
        public var duration: MediaTime?
        public var generation: UInt32 = 0
        /// `Packet.isDiscardable`: the decoder drops the frame.
        public var isDiscardable = false

        @inlinable
        init(pts: MediaTime? = nil, duration: MediaTime? = nil, generation: UInt32 = 0, isDiscardable: Bool = false) {
            self.pts = pts
            self.duration = duration
            self.generation = generation
            self.isDiscardable = isDiscardable
        }
    }

    /// A frame's time, as `VideoFrame` takes it.
    public struct FrameTiming: Sendable {
        public var pts: MediaTime
        public var duration: MediaTime
        public var generation: UInt32

        @inlinable
        init(pts: MediaTime, duration: MediaTime, generation: UInt32) {
            self.pts = pts
            self.duration = duration
            self.generation = generation
        }
    }

    /// Packets a decoder may hold before their frame comes out: above libavcodec's reordering (16) plus frame threads,
    /// and dav1d's frame contexts (8). Older numbers are not trusted.
    @inlinable public static var capacity: Int { 64 }

    // Unchecked below: one thread touches them, and a dynamic check would cost every packet.
    /// `capacity` long.
    @exclusivity(unchecked) @usableFromInline var timings = InlineArray<64, Timing>(repeating: Timing())
    /// The latest packet's number; wraps to 1, so 0 is never stamped.
    @exclusivity(unchecked) @usableFromInline var sequence = 0
    /// Of the latest packet; frames without timing (none expected) take it.
    @exclusivity(unchecked) @usableFromInline var generation: UInt32 = 0
    @exclusivity(unchecked) @usableFromInline var lastPTS: MediaTime?
    @exclusivity(unchecked) @usableFromInline var lastDuration: MediaTime

    /// `frameRate` gives the duration until a packet has one (1/30 s without it).
    public init(frameRate: FrameRate?) {
        lastDuration = frameRate?.frameDuration ?? MediaTime(value: 1, timescale: 30)
    }

    /// Records `packet`'s facts under the next sequence number (never 0), which the decoder carries to its frame.
    @inlinable @inline(__always)
    public func stamp(_ packet: Packet) -> Int {
        sequence = sequence == Int.max ? 1 : sequence + 1
        generation = packet.generation
        timings[sequence % Self.capacity] = Timing(
            pts: packet.pts, duration: packet.duration, generation: packet.generation, isDiscardable: packet.isDiscardable
        )
        return sequence
    }

    /// The facts stamped under `number`; `nil` for 0 or a number older than the latest `capacity`.
    @inlinable
    public func timing(_ number: Int) -> Timing? {
        number > 0 && number > sequence - Self.capacity ? timings[number % Self.capacity] : nil
    }

    /// The next frame's time from its packet's `timing`: the packet's PTS, else `decoderPTS` (the decoder's own guess),
    /// else the previous frame's end; the previous frame's end too when not after it.
    @inlinable @inline(__always)
    public func frame(_ timing: Timing?, decoderPTS: MediaTime? = nil) -> FrameTiming {
        let duration = timing?.duration ?? lastDuration
        var pts = timing?.pts ?? decoderPTS
        if let last = lastPTS, pts.map({ $0 <= last }) ?? true { pts = last + lastDuration }
        let time = pts ?? .zero
        lastPTS = time
        lastDuration = duration
        return FrameTiming(pts: time, duration: duration, generation: timing?.generation ?? generation)
    }

    /// The decoder flushed: the next frame takes its packet's time, even if earlier.
    @inlinable
    public func flush() {
        lastPTS = nil
    }
}
