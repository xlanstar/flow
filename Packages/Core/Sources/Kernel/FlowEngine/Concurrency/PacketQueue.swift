public import FlowModuleAPI

/// Entry of a packet ring.
@_spi(Benchmark) public enum PacketEntry {
    case packet(Packet)
    /// End of stream for a generation.
    case end(Generation)
}

extension PacketEntry {
    var generation: Generation {
        switch self {
        case .packet(let packet): Generation(packet.generation)
        case .end(let generation): generation
        }
    }
}

/// Packet ring from the Demux thread to one decode thread.
@_spi(Benchmark) public final class PacketQueue: Sendable {
    let trackIndex: Int
    /// Taking packets down to `EngineConfiguration.packetLowWater` wakes the Demux thread, so it reads in bursts.
    let ring: WakingRing<PacketEntry, Wakeup>
    /// The consuming decode thread's wakeup.
    let consumerWakeup: Wakeup

    /// For Benchmarks: nothing waits on either side.
    public convenience init(capacity: Int) {
        self.init(trackIndex: 0, capacity: capacity, lowWater: 0, consumerWakeup: Wakeup(), producerWakeup: Wakeup())
    }

    /// - Parameter producerWakeup: The Demux thread's.
    init(trackIndex: Int, capacity: Int, lowWater: Int, consumerWakeup: Wakeup, producerWakeup: Wakeup) {
        self.trackIndex = trackIndex
        ring = WakingRing(capacity: capacity, lowWater: lowWater, producer: producerWakeup, waitsWhenFull: true, consumer: consumerWakeup)
        self.consumerWakeup = consumerWakeup
    }

    /// Decode thread.
    public func pop() -> PacketEntry? {
        ring.pop()
    }

    /// Demux thread. Returns `false` if the ring is full.
    public func push(_ slot: PacketEntry) -> Bool {
        ring.push(slot)
    }
}
