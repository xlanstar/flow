// Format matrix (docs/architecture.md#testing): one frame of every case in `Case.all` (codec, pixel format, color space,
// range, chroma siting, container) through the shipped player on an offscreen display, against the reference the clip
// was made from, as one contact sheet. Report only.
//
//   swift run -c release --package-path Benchmarks FormatMatrix [options]
//
// Options:
//   --out DIR        Output directory (default tmp/format-matrix): sheet.png, report.json, report.md,
//                    cases/<id>.{flow,reference,diff}.png, and the clips in clips/ (kept between runs)
//   --frame N        Frame to show (default 7, a B-frame in most clips)
//   --filter REGEX   Only cases whose id matches
//   --columns N      Cells per row (default 4)
//   --force          Re-encode every clip
//   --list           Print the cases and exit
//
// Needs Homebrew ffmpeg (libx264, libx265, libvpx, SVT-AV1). Exit status 1 if a case fails or regresses (failures of
// colors docs/codecs.md does not cover only show).
import CoreGraphics
import FlowMedia
import Foundation

/// Command line: `--key value` options and `--flag`s.
struct Options {
    var output: URL
    var frame = 7
    var columns = 4
    var filter: String?
    var force = false
    var list = false
    var help = false

    init(_ arguments: [String]) throws {
        var arguments = arguments[...]
        var values: [String: String] = [:]
        while let argument = arguments.popFirst() {
            guard argument.hasPrefix("--") else { throw FormatMatrixError("unexpected \(argument)") }
            switch argument.dropFirst(2) {
            case "force": force = true
            case "list": list = true
            case "help": help = true
            case let key:
                guard let value = arguments.popFirst() else { throw FormatMatrixError("\(argument) needs a value") }
                values[String(key)] = value
            }
        }
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        output = values["out"].map { URL(filePath: $0) } ?? root.appending(path: "tmp/format-matrix")
        frame = try values["frame"].map(Self.number) ?? frame
        columns = try max(values["columns"].map(Self.number) ?? columns, 1)
        filter = values["filter"]
        guard (0..<(1 << Pattern.codeBits)).contains(frame) else { throw FormatMatrixError("--frame must be in 0..<\(1 << Pattern.codeBits)") }
    }

    private static func number(_ string: String) throws -> Int {
        guard let number = Int(string) else { throw FormatMatrixError("\(string) is not a number") }
        return number
    }

    func cases() throws -> [Case] {
        guard let filter else { return Case.all }
        let regex = try Regex(filter)
        return Case.all.filter { $0.id.contains(regex) }
    }
}

func padded(_ string: String, _ width: Int) -> String {
    string.padding(toLength: max(width, string.count), withPad: " ", startingAt: 0)
}

@MainActor
func main() async throws {
    // An encoder that exits early closes its stdin; the write must fail instead of killing the process.
    signal(SIGPIPE, SIG_IGN)
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    if options.help {
        print("swift run -c release --package-path Benchmarks FormatMatrix [--out DIR] [--frame N] [--filter REGEX] [--columns N] [--force] [--list]")
        return
    }
    let cases = try options.cases()
    if options.list {
        for testCase in cases {
            print("\(padded(testCase.id, 20)) \(padded(testCase.expectation.rawValue, 13)) \(testCase.title) · \(testCase.color.label)")
        }
        return
    }
    guard !cases.isEmpty else { throw FormatMatrixError("no case matches") }

    let evaluations = await evaluate(cases, options: options)
    let sheetURL = try write(evaluations, options: options)
    let counts = Status.allCases.map { status in "\(status.rawValue) \(evaluations.filter { $0.status == status }.count)" }
    print("\n\(counts.joined(separator: ", ")); undocumented \(evaluations.filter(\.undocumented).count)")
    print("Sheet: \(sheetURL.path(percentEncoded: false))")
    // Exotic colors docs/codecs.md does not cover are approximated by design; they inform, not fail.
    if evaluations.contains(where: { ($0.status == .fail && $0.expectation != .undocumented) || $0.status == .regression }) { exit(1) }
}

/// Makes the clips, then plays and judges each one.
@MainActor
func evaluate(_ cases: [Case], options: Options) async -> [Evaluation] {
    let clips = options.output.appending(path: "clips")
    print("Encoding \(cases.count) clips in \(clips.path(percentEncoded: false))…")
    let (frame, force) = (options.frame, options.force)
    let fixtures = await Task.detached { Fixtures.prepare(cases, in: clips, frame: frame, force: force) }.value

    var evaluations: [Evaluation] = []
    for testCase in cases {
        let fixture = fixtures[testCase.id] ?? .failed("not made")
        var capture: Capture.Result?
        switch fixture {
        case .ready(let url, _), .invalid(let url, _, _):
            capture = await Capture.run(url, size: testCase.size, frame: frame, frameRate: 30)
        case .failed:
            break
        }
        let evaluation = Evaluation(testCase, fixture: fixture, capture: capture, frame: frame)
        evaluations.append(evaluation)
        let deltaE = evaluation.metrics.map { String(format: "ΔE %4.1f ", $0.maxDeltaE) + $0.worstPatch } ?? ""
        print("\(padded(evaluation.status.rawValue, 12)) \(padded(deltaE, 20)) \(padded(testCase.id, 20)) \(evaluation.problems.joined(separator: "; "))")
    }
    return evaluations
}

/// Writes the sheet, per-case images, and reports; returns the sheet's URL.
@MainActor
func write(_ evaluations: [Evaluation], options: Options) throws -> URL {
    let output = options.output
    try FileManager.default.createDirectory(at: output.appending(path: "cases"), withIntermediateDirectories: true)
    for evaluation in evaluations {
        let base = output.appending(path: "cases/\(evaluation.id)")
        if let image = Sheet.makeImage(evaluation.reference) { try Sheet.writePNG(image, to: base.appendingPathExtension("reference.png")) }
        if let image = evaluation.flow.flatMap(Sheet.makeImage) { try Sheet.writePNG(image, to: base.appendingPathExtension("flow.png")) }
        if let heat = evaluation.heat, let image = Sheet.heatImage(heat, size: evaluation.reference.size) {
            try Sheet.writePNG(image, to: base.appendingPathExtension("diff.png"))
        }
    }

    let environment = Environment.current
    let header = Sheet.Header(
        title: "Flow format matrix — frame \(options.frame)",
        lines: [
            "\(environment.machine) · macOS \(environment.system) · \(environment.commit) · \(environment.date)",
            "每格：左為 Flow 經出貨的 player（FFmpeg demux → 解碼器 → Metal 4 Display Graph）offscreen 畫出的幀，依 plan 的輸出色彩解讀；"
                + "右上為由編碼前訊號算出的參考，右下為逐像素 ΔE",
        ]
    )
    guard let sheet = Sheet.draw(evaluations, header: header, columns: options.columns) else { throw FormatMatrixError("cannot draw the sheet") }
    let sheetURL = output.appending(path: "sheet.png")
    try Sheet.writePNG(sheet, to: sheetURL)

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(Report(environment: environment, frame: options.frame, cases: evaluations)).write(to: output.appending(path: "report.json"))
    try Report.markdown(evaluations, environment: environment, frame: options.frame)
        .write(to: output.appending(path: "report.md"), atomically: true, encoding: .utf8)
    return sheetURL
}

struct Environment: Encodable {
    var machine: String
    var system: String
    var commit: String
    var date: String

    static var current: Environment {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var brand = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &brand, &size, nil, 0)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let directory = URL(filePath: #filePath).deletingLastPathComponent().path(percentEncoded: false)
        let git = Process()
        git.executableURL = URL(filePath: "/usr/bin/git")
        git.arguments = ["-C", directory, "describe", "--always", "--dirty"]
        let pipe = Pipe()
        git.standardOutput = pipe
        git.standardError = FileHandle.nullDevice
        try? git.run()
        git.waitUntilExit()
        let commit = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return Environment(
            machine: String(decoding: brand.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
            system: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            commit: commit.trimmingCharacters(in: .whitespacesAndNewlines),
            date: ISO8601DateFormatter().string(from: Date())
        )
    }
}

struct Report: Encodable {
    var environment: Environment
    var frame: Int
    var cases: [Evaluation]

    static func markdown(_ evaluations: [Evaluation], environment: Environment, frame: Int) -> String {
        var lines = [
            "# Flow format matrix",
            "",
            "\(environment.machine) · macOS \(environment.system) · \(environment.commit) · frame \(frame)",
            "",
            "| Case | Status | Support | Parse | Render | ΔE max | PSNR | Notes |",
            "| --- | --- | --- | --- | --- | --- | --- | --- |",
        ]
        for evaluation in evaluations {
            let support = evaluation.supported ? (evaluation.undocumented ? "✓ (undocumented)" : "✓") : "✗"
            let notes = evaluation.problems.joined(separator: "; ").replacingOccurrences(of: "|", with: "\\|")
            let deltaE = evaluation.metrics.map { String(format: "%.2f", $0.maxDeltaE) } ?? ""
            let psnr = evaluation.metrics.map { String(format: "%.1f", $0.psnr) } ?? ""
            let cells = [
                "`\(evaluation.id)` \(evaluation.title)", evaluation.status.rawValue, support, evaluation.parse.level.rawValue,
                evaluation.render.level.rawValue, deltaE, psnr, notes,
            ]
            lines.append("| \(cells.joined(separator: " | ")) |")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

do {
    try await main()
} catch {
    FileHandle.standardError.write(Data("format-matrix: \(error)\n".utf8))
    exit(2)
}
