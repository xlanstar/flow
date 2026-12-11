// Shader GPU time (report only): each case's plan compiled by `DisplayGraph` with FlowEffects' nodes, drawn from a
// synthetic frame into an IOSurface target like a drawable, `--frames` times per command buffer; reports GPU time per
// frame and, against `--reference`, how far the output moved (docs/benchmark.md#shader).
//
//   swift run -c release --package-path Benchmarks ShaderBench [options]
//
// Options:
//   --filter REGEX     Only cases whose id matches
//   --frames N         Frames per command buffer (default: about 4 ms of GPU time)
//   --samples N        Command buffers measured per case (default 25), after 300 ms of warm-up, so the GPU clocks up
//   --gap-ms N         Sparse: no warm-up, and each command buffer one frame N ms after the last, like a subtitle
//                      redrawn over paused video, so the GPU clocks down
//   --out DIR          Writes report.json and each case's target (<id>.bin) to DIR
//   --reference DIR    Compares each case's target with DIR/<id>.bin (an earlier --out) and its time with report.json
//   --list             Print the cases and exit
//
// Runs hold an exclusive lock on /tmp/flow-shaderbench.lock, so concurrent runs measure one at a time.
import Darwin
import FlowGraph
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import Foundation
import IOSurface

struct Options {
    var filter: String?
    var frames: Int?
    var samples = 25
    var gapMilliseconds: Int?
    var output: URL?
    var reference: URL?
    var list = false

    init(_ arguments: [String]) throws {
        var arguments = arguments[...]
        while let argument = arguments.popFirst() {
            func value() throws -> String {
                guard let value = arguments.popFirst() else { throw BenchError("\(argument) needs a value") }
                return value
            }
            switch argument {
            case "--filter": filter = try value()
            case "--frames": frames = try Int(value()) ?? frames
            case "--samples": samples = try Int(value()) ?? samples
            case "--gap-ms": gapMilliseconds = try Int(value())
            case "--out": output = try URL(filePath: value())
            case "--reference": reference = try URL(filePath: value())
            case "--list": list = true
            default: throw BenchError("unknown option \(argument)")
            }
        }
    }
}

struct BenchError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// One case's result, as report.json stores it.
struct Result: Codable {
    var id: String
    var passes: Int
    /// GPU microseconds per frame.
    var median: Double
    var min: Double
    var p90: Double
    var format: String
    var width: Int
    var height: Int
}

/// Differences in code values between two targets of one format.
struct Difference {
    var maxCode: Double
    var meanCode: Double
    var psnr: Double
    var differing: Int
}

/// A case's target read back on the CPU: rows of `bytesPerRow` bytes.
struct Target {
    var bytes: [UInt8]
    var bytesPerRow: Int
    var format: DisplayPixelFormat
    var size: PixelSize

    /// `image`, an IOSurface of `format`.
    init(_ image: RenderedImage, format: DisplayPixelFormat) throws {
        guard let surface = image.contents as? IOSurface else { throw BenchError("output is not an IOSurface") }
        IOSurfaceLock(surface, .readOnly, nil)
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        bytes = Array(UnsafeBufferPointer(start: base, count: bytesPerRow * IOSurfaceGetHeight(surface)))
        self.format = format
        size = image.size
    }

    /// The RGB code values of pixel `x` of the row at byte `row` in `bytes`.
    private func codes(_ bytes: UnsafeRawBufferPointer, row: Int, x: Int) -> SIMD3<Double> {
        switch format {
        case .bgra8Unorm:
            return SIMD3(Double(bytes[row + x * 4]), Double(bytes[row + x * 4 + 1]), Double(bytes[row + x * 4 + 2]))
        case .rgb10a2Unorm:
            let word = bytes.load(fromByteOffset: row + x * 4, as: UInt32.self)
            return SIMD3(Double(word & 0x3FF), Double(word >> 10 & 0x3FF), Double(word >> 20 & 0x3FF))
        case .bgr10a2Unorm:
            let word = bytes.load(fromByteOffset: row + x * 4, as: UInt32.self)
            return SIMD3(Double(word >> 20 & 0x3FF), Double(word >> 10 & 0x3FF), Double(word & 0x3FF))
        case .rgba16Float:
            func half(_ channel: Int) -> Double {
                Double(Float16(bitPattern: bytes.load(fromByteOffset: row + x * 8 + channel * 2, as: UInt16.self)))
            }
            return SIMD3(half(0), half(1), half(2))
        }
    }

    /// How far this target moved from `old`, the bytes of an earlier target of the same format and size.
    func difference(from old: [UInt8]) -> Difference {
        var maxCode = 0.0, sum = 0.0, squared = 0.0, differing = 0
        let peak: Double = switch format {
        case .bgra8Unorm: 255
        case .rgb10a2Unorm, .bgr10a2Unorm: 1023
        case .rgba16Float: 1
        }
        old.withUnsafeBytes { old in
            bytes.withUnsafeBytes { new in
                for y in 0..<size.height {
                    let row = y * bytesPerRow
                    for x in 0..<size.width {
                        let change = codes(new, row: row, x: x) - codes(old, row: row, x: x)
                        let delta = change.replacing(with: -change, where: change .< 0)
                        maxCode = max(maxCode, delta.max())
                        sum += delta.sum()
                        squared += (delta * delta).sum()
                        if delta.max() > 0 { differing += 1 }
                    }
                }
            }
        }
        let channels = Double(max(size.width * size.height * 3, 1))
        let mse = squared / channels
        return Difference(
            maxCode: maxCode,
            meanCode: sum / channels,
            psnr: mse == 0 ? .infinity : 10 * log10(peak * peak / mse),
            differing: differing
        )
    }
}

func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
    sorted[min(Int((Double(sorted.count - 1) * fraction).rounded()), sorted.count - 1)]
}

func pad(_ string: String, _ width: Int) -> String {
    string.padding(toLength: max(width, string.count), withPad: " ", startingAt: 0)
}

/// GPU time of `item` and its target after one frame.
func measure(_ item: BenchCase, options: Options) throws -> (Result, Target) {
    let built = try item.build()
    let probe = try ShaderProbe(
        built.plan, nodes: built.nodes, states: built.states, frame: built.frame, overlay: built.overlay, redraws: item.redraw
    )
    let start = ContinuousClock.now
    var perFrame = try probe.run(frames: 1)
    var samples: [Double] = []
    if let gap = options.gapMilliseconds {
        for _ in 0..<options.samples {
            usleep(useconds_t(gap * 1000))
            try samples.append(probe.run(frames: 1) * 1e6)
        }
    } else {
        while ContinuousClock.now - start < .milliseconds(300) {
            perFrame = try probe.run(frames: min(max(Int(0.004 / perFrame), 1), 400))
        }
        let frames = options.frames ?? min(max(Int(0.004 / perFrame), 1), 400)
        for _ in 0..<options.samples {
            try samples.append(probe.run(frames: frames) * 1e6)
        }
    }
    samples.sort()
    // One frame for the output, so it is the frame's own.
    _ = try probe.run(frames: 1)
    let output = built.plan.output
    let result = Result(
        id: item.id,
        passes: probe.passes,
        median: percentile(samples, 0.5),
        min: samples[0],
        p90: percentile(samples, 0.9),
        format: "\(output.pixelFormat)",
        width: output.size.width,
        height: output.size.height
    )
    return try (result, Target(probe.output, format: output.pixelFormat))
}

/// The time and output columns against `--reference`.
func referenceColumns(_ result: Result, _ target: Target, old: Result?, oldBytes: Data?) -> String {
    var line = if let old {
        pad(String(format: " %+.1f%%", (result.median / old.median - 1) * 100), 10)
    } else {
        pad(" n/a", 10)
    }
    guard let oldBytes, oldBytes.count == target.bytes.count else { return line + "no reference output" }
    let difference = target.difference(from: Array(oldBytes))
    line += [
        pad(String(format: "%.4g", difference.maxCode), 9), pad(String(format: "%.4g", difference.meanCode), 10),
        pad(difference.psnr.isInfinite ? "inf" : String(format: "%.1f", difference.psnr), 8), "\(difference.differing)",
    ].joined(separator: " ")
    return line
}

/// The cases `--filter` matches.
func selectedCases(_ options: Options) throws -> [BenchCase] {
    guard let filter = options.filter else { return BenchCase.all }
    let regex = try Regex(filter)
    return BenchCase.all.filter { $0.id.contains(regex) }
}

func run() throws {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    let cases = try selectedCases(options)
    if options.list {
        for item in cases { print(item.id) }
        return
    }
    let lock = open("/tmp/flow-shaderbench.lock", O_CREAT | O_RDWR, 0o666)
    guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw BenchError("lock") }
    defer { flock(lock, LOCK_UN); close(lock) }

    let reference: [String: Result] = try options.reference.map { directory in
        let data = try Data(contentsOf: directory.appending(path: "report.json"))
        return try Dictionary(uniqueKeysWithValues: JSONDecoder().decode([Result].self, from: data).map { ($0.id, $0) })
    } ?? [:]
    if let output = options.output {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    print(
        pad("case", 34),
        pad("passes", 6),
        pad("median µs", 10),
        pad("min", 9),
        pad("p90", 9),
        options.reference == nil ? "" : "Δmedian   maxΔcode  meanΔcode  PSNR dB  differing px"
    )
    var results: [Result] = []
    var failed = false
    for item in cases {
        do {
            let (result, target) = try measure(item, options: options)
            results.append(result)
            var line = [
                pad(item.id, 34), pad("\(result.passes)", 6), pad(String(format: "%.1f", result.median), 10),
                pad(String(format: "%.1f", result.min), 9), pad(String(format: "%.1f", result.p90), 9),
            ].joined(separator: " ")
            if let directory = options.reference {
                let oldBytes = try? Data(contentsOf: directory.appending(path: "\(item.id).bin"))
                line += referenceColumns(result, target, old: reference[item.id], oldBytes: oldBytes)
            }
            print(line)
            if let output = options.output {
                try Data(target.bytes).write(to: output.appending(path: "\(item.id).bin"))
            }
        } catch {
            failed = true
            print(pad(item.id, 34), "FAILED: \(error)")
        }
    }
    if let output = options.output {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(results).write(to: output.appending(path: "report.json"))
    }
    if failed { exit(1) }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("ShaderBench: \(error)\n".utf8))
    exit(1)
}
