import BenchmarkSupport
import Foundation

/// GPU time per Metal client between two `GPUSampler.clients()` samples, as a percentage of `seconds`.
struct GPUDelta {
    let start: [Int32: GPUSampler.Client]
    let end: [Int32: GPUSampler.Client]
    let seconds: Double

    func percent(_ pids: [Int32]) -> Double {
        let nanoseconds = pids.reduce(UInt64(0)) { sum, pid in
            sum + ((end[pid]?.gpuTimeNanoseconds ?? 0) &- (start[pid]?.gpuTimeNanoseconds ?? 0))
        }
        return Double(nanoseconds) / (seconds * 1e7)
    }

    var windowServer: Double { percent(end.values.filter { $0.name == "WindowServer" }.map(\.pid)) }
    var all: Double { percent(Array(end.keys)) }

    /// Busy clients besides WindowServer and `excluding`, which add WindowServer work of their own.
    func others(excluding pids: Set<Int32>) -> String {
        end.values
            .filter { $0.name != "WindowServer" && !pids.contains($0.pid) }
            .map { ($0.name, percent([$0.pid])) }
            .filter { $0.1 >= 0.05 }
            .sorted { $0.1 > $1.1 }
            .map { "\($0.0) \(String(format: "%.2f", $0.1))" }
            .joined(separator: ", ")
    }
}

extension Duration {
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
