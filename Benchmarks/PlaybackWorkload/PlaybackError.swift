import BenchmarkSupport
import FlowSampling

enum PlaybackError: Error, CustomStringConvertible {
    case sampler(SamplerError)
    case corpus(BenchmarkFailure)
    /// The player failed or did not reach the expected state.
    case workload(String)

    var description: String {
        switch self {
        case .sampler(let error): "sampler failed: \(error)"
        case .corpus(let failure): failure.description
        case .workload(let message): message
        }
    }
}
