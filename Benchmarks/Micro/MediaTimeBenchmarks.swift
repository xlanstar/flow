import Benchmark
import FlowMedia

func mediaTimeBenchmarks() {
    // Frame selection and end checks convert every PTS to nanoseconds; MP4 video tracks use timescales like 90 kHz.
    Benchmark("MediaTime.nanoseconds", configuration: hotPathConfiguration(.mega)) { benchmark in
        for index in benchmark.scaledIterations {
            blackHole(MediaTime(value: Int64(index) * 1500, timescale: 90_000).nanoseconds)
        }
    }

    // Ordering across timescales cross-multiplies in 128 bits; equal timescales take a shortcut.
    Benchmark("MediaTime.compare", configuration: hotPathConfiguration(.mega)) { benchmark in
        for index in benchmark.scaledIterations {
            let pts = MediaTime(value: Int64(index) * 1500, timescale: 90_000)
            blackHole(pts < MediaTime(nanoseconds: Int64(index) * 16_666_667))
        }
    }
}
