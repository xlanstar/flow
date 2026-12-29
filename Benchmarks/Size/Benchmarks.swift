import Benchmark
import Foundation

// Gates `scripts/bench-size.sh` output (docs/benchmark.md#binary-size); run through `scripts/bench.sh size`.
// Registers nothing without `FLOW_SIZE_REPORT`, so plain `swift package benchmark` skips it.
let benchmarks: @Sendable () -> Void = {
    guard let path = ProcessInfo.processInfo.environment["FLOW_SIZE_REPORT"] else { return }
    let report: SizeReport
    do {
        report = try JSONDecoder().decode(SizeReport.self, from: Data(contentsOf: URL(filePath: path)))
    } catch {
        fatalError("FLOW_SIZE_REPORT: cannot read \(path): \(error)")
    }
    // No environment check: sizes depend only on the build and, for `executable.extraDylibCount`, the macOS version
    // (History/ records it); the archive was measured before this process started.
    let values = report.values
    var thresholds = Dictionary(uniqueKeysWithValues: values.keys.map { ($0, BenchmarkThresholds()) })
    // docs/benchmark.md#abstraction-tax: binary ≤ +50 KB, and no dylib loaded at launch beyond AppKit's (PERF-02);
    // `executable.dylibCount` also counts dylibs AppKit loads anyway, so it is only recorded.
    thresholds[SizeReport.metric("totalBytes")] = BenchmarkThresholds(absolute: [.p50: 51_200])
    thresholds[SizeReport.metric("executable.extraDylibCount")] = BenchmarkThresholds(absolute: BenchmarkThresholds.Absolute.strict)

    Benchmark(
        report.subject,
        configuration: .init(metrics: Array(values.keys), warmupIterations: 0, maxIterations: 1, thresholds: thresholds)
    ) { benchmark in
        for (metric, value) in values {
            benchmark.measurement(metric, value)
        }
    }
}

/// `scripts/bench-size.sh` JSON.
struct SizeReport: Decodable {
    struct Segment: Decodable {
        var filesize: Int
    }

    struct Executable: Decodable {
        var path: String
        var sliceBytes: Int
        var segments: [String: Segment]
        var dylibCount: Int
        var extraDylibCount: Int
    }

    struct Item: Decodable {
        var name: String
        var bytes: Int
    }

    struct LinkMap: Decodable {
        var symbolBytes: Int
        var byModule: [String: Int]
    }

    var totalBytes: Int
    var executable: Executable
    var frameworks: [Item]
    var metallibs: [Item]
    var resources: [Item]
    var linkMap: LinkMap?

    /// Executable name, so a new product starts a new baseline.
    var subject: String {
        URL(filePath: executable.path).lastPathComponent
    }

    var values: [BenchmarkMetric: Int] {
        var result: [String: Int] = [
            "totalBytes": totalBytes,
            "executable.sliceBytes": executable.sliceBytes,
            "executable.dylibCount": executable.dylibCount,
            "executable.extraDylibCount": executable.extraDylibCount,
        ]
        for (name, segment) in executable.segments {
            result["executable.\(name).bytes"] = segment.filesize
        }
        for item in frameworks {
            result["frameworks.\(item.name).bytes"] = item.bytes
        }
        for item in metallibs {
            result["metallibs.\(item.name).bytes"] = item.bytes
        }
        for item in resources {
            result["resources.\(item.name).bytes"] = item.bytes
        }
        if let linkMap {
            result["linkMap.symbolBytes"] = linkMap.symbolBytes
            for (module, bytes) in linkMap.byModule {
                result["modules.\(module).symbolBytes"] = bytes
            }
        }
        return Dictionary(uniqueKeysWithValues: result.map { (Self.metric($0.key), $0.value) })
    }

    static func metric(_ name: String) -> BenchmarkMetric {
        .custom(name, polarity: .prefersSmaller, useScalingFactor: false)
    }
}
