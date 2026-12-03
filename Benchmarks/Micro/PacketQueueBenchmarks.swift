import Benchmark
@_spi(Benchmark) import FlowEngine

func packetQueueBenchmarks() {
    // The Demux thread queues a packet and a decode thread takes it. The buffer outlives the packet here; in playback the
    // decode thread releases the demuxer's buffer, which is the library's cost.
    Benchmark("PacketQueue.pushPop", configuration: hotPathConfiguration(.kilo)) { benchmark in
        let queue = PacketQueue(capacity: 1024)
        let buffer = PacketBuffer(count: 64)
        let packet = buffer.packet()
        benchmark.measure(keeping: queue, buffer) {
            for _ in benchmark.scaledIterations {
                _ = queue.push(.packet(packet))
                blackHole(queue.pop())
            }
        }
    }
}
