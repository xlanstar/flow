import Benchmark
import FlowModuleAPI

func spscRingBenchmarks() {
    Benchmark("SPSCRing.pushPop", configuration: hotPathConfiguration(.mega)) { benchmark in
        let ring = SPSCRing<Int>(capacity: 64)
        benchmark.measure(keeping: ring) {
            for index in benchmark.scaledIterations {
                _ = ring.push(index)
                blackHole(ring.pop())
            }
        }
    }
}
