// Compositing probe (docs/benchmark.md#compositing): whether WindowServer composites video on the GPU or scans it out directly.
//
//   swift run -c release --package-path Benchmarks Compositing [mode] [options]
//
// Modes:
//   (default)          Synthetic frames through `AVSampleBufferDisplayLayer`, one case per combination of
//                      --formats (four-character codes), --sizes (`view` or WxH), --fps, --colors (sdr, p3, 2020, pq,
//                      hlg; `@center`, `@left`, `@topleft` tags a chroma location), --overlays (none, translucent,
//                      material, hidden, swiftui), --timing (immediate, timebase)
//   --engine FILE      Flow's engine plays FILE in the probe's window, built as the window flags ask
//   --app APP          APP (Flow.app) plays --files with each of --variants 'name=launch arguments;…'
//   --idle SECONDS     GPU per client while whatever is on screen runs
// Options: --repeat N, --warmup S, --duration S, --window WxH, --screenshots DIR, window flags (`WindowStyle`),
// --fullscreen, --pool, --link-thread, --paced, --late-window, --no-backdrop, --attributes.
//
// Every case runs in rounds; frames and engine report each run, the app mode medians (WindowServer: the minimum, since
// other apps only add to it). Needs an unlocked screen; the backdrop covers it while measuring.
import AppKit
import BenchmarkSupport
import CoreMedia
import Foundation

@MainActor
func main() async {
    let options: Options
    do {
        options = try Options(CommandLine.arguments.dropFirst())
    } catch {
        fail("\(error)")
    }
    let repeats = Int(options["repeat"] ?? "1") ?? 1
    if let seconds = options["idle"].flatMap(Double.init) {
        await idle(seconds: seconds, options: options)
    } else if let file = options["engine"] {
        for _ in 0..<repeats {
            do {
                try await EngineRun.run(file: URL(filePath: file), options: options)
            } catch {
                fail("\(error)")
            }
        }
    } else if let app = options["app"] {
        await runApp(URL(filePath: app), options: options, repeats: repeats)
    } else {
        await runFrames(options: options, repeats: repeats)
    }
    exit(0)
}

@MainActor
func runFrames(options: Options, repeats: Int) async {
    let cases: [(label: String, testCase: Case)]
    do {
        cases = try frameCases(options)
    } catch {
        fail("\(error)")
    }
    if let directory = options["screenshots"] {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }
    let probe = Probe(options: options)
    // Let the window (and a full-screen transition) settle.
    try? await Task.sleep(for: .seconds(options.has("fullscreen") ? 3 : 1))
    if options.has("attributes") { print("recommendedPixelBufferAttributes: \(probe.recommendedAttributes)") }

    // Rounds over every case, so drift in background activity spreads over all of them; each case reports its
    // quietest round, since other apps only ever add WindowServer work.
    var results: [String: [Result]] = [:]
    print(Result.header)
    for round in 0..<repeats {
        for (label, testCase) in cases {
            let result = await probe.run(testCase, label: label)
            if repeats > 1 { FileHandle.standardError.write(Data("round \(round): \(result.row)\n".utf8)) }
            results[label, default: []].append(result)
            try? await Task.sleep(for: .seconds(1))
        }
    }
    for (label, _) in cases {
        guard let runs = results[label], let quietest = runs.min(by: { $0.windowServerGPU < $1.windowServerGPU }) else { continue }
        print(quietest.row)
    }
}

/// Every combination of the list options.
func frameCases(_ options: Options) throws -> [(label: String, testCase: Case)] {
    var cases: [(label: String, testCase: Case)] = []
    let axes = ["formats", "sizes", "fps", "colors", "overlays", "timing"]
    let fallbacks = ["420v", "view", "24", "sdr", "none", "immediate"]
    var combinations: [[String]] = [[]]
    for (axis, fallback) in zip(axes, fallbacks) {
        combinations = combinations.flatMap { prefix in options.list(axis, fallback).map { prefix + [$0] } }
    }
    for values in combinations {
        let testCase = try Case(
            format: FourCC.code(values[0]),
            size: values[1] == "view" ? nil : Options.size(values[1]),
            fps: Double(values[2]) ?? 24,
            color: ColorTags.named(values[3]),
            overlay: Case.Overlay(rawValue: values[4]) ?? .none,
            timing: Case.Timing(rawValue: values[5]) ?? .immediate
        )
        cases.append((values.joined(separator: "-"), testCase))
    }
    return cases
}

/// Every file with every variant's launch arguments, in rounds; prints each run, then the median per case.
@MainActor
func runApp(_ app: URL, options: Options, repeats: Int) async {
    let backdrop = Windows.backdrop()
    defer { backdrop.close() }
    let variants = (options["variants"] ?? "default=").split(separator: ";").map { entry in
        let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
        return AppVariant(name: parts[0], arguments: parts.count > 1 ? parts[1].split(separator: " ").map(String.init) : [])
    }
    var results: [String: [AppResult]] = [:]
    var order: [String] = []
    print(AppResult.header)
    for _ in 0..<repeats {
        for file in options.list("files", "").map({ URL(filePath: $0) }) {
            for variant in variants {
                let result = await AppRun.run(
                    app: app,
                    file: file,
                    variant: variant,
                    warmup: options.number("warmup", 5),
                    duration: options.number("duration", 10)
                )
                print(result.row)
                fflush(stdout)
                if results[result.label] == nil { order.append(result.label) }
                results[result.label, default: []].append(result)
                // Let the decoder service exit before the next run.
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    guard repeats > 1 else { return }
    print("median (WindowServer GPU: minimum, since other apps only add to it)")
    for label in order {
        guard let runs = results[label] else { continue }
        func median(_ value: (AppResult) -> Double) -> Double {
            let sorted = runs.map(value).sorted()
            return sorted[sorted.count / 2]
        }
        var row = AppResult(label: label)
        row.flowCPU = median(\.flowCPU)
        row.flowMilliwatts = median(\.flowMilliwatts)
        row.decoderCPU = median(\.decoderCPU)
        row.instructionsPerSecond = median(\.instructionsPerSecond)
        row.flowGPU = median(\.flowGPU)
        row.windowServerGPU = runs.map(\.windowServerGPU).min() ?? 0
        row.allGPU = median(\.allGPU)
        row.flowFootprintMB = median(\.flowFootprintMB)
        row.status = runs.allSatisfy { $0.status == "ok" } ? "ok" : runs.map(\.status).joined(separator: ", ")
        print(row.row)
    }
}

/// GPU per client over `seconds`, after `--warmup`.
@MainActor
func idle(seconds: Double, options: Options) async {
    let backdrop = options.has("no-backdrop") ? nil : Windows.backdrop()
    defer { backdrop?.close() }
    try? await Task.sleep(for: .seconds(options.number("warmup", 0)))
    let start = GPUSampler.clients()
    try? await Task.sleep(for: .seconds(seconds))
    let gpu = GPUDelta(start: start, end: GPUSampler.clients(), seconds: seconds)
    print(String(format: "WindowServer %.2f%% | all %.2f%% | %@", gpu.windowServer, gpu.all, gpu.others(excluding: [])))
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("Compositing: \(message)\n".utf8))
    exit(64)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
Task { @MainActor in await main() }
app.run()
