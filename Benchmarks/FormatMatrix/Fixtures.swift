import FlowMedia
import Foundation

/// Encodes each case with Homebrew ffmpeg from `Pattern` frames, then checks the clip with ffprobe, so a case whose
/// clip does not say what it should is reported as a fixture problem, not as Flow's.
enum Fixtures {
    /// Frames per clip; the GOP has B-frames, so the measured frame is usually out of decode order.
    static func frameCount(target: Int) -> Int { max(target + 6, 12) }

    struct Probe: Decodable, Encodable {
        var codec_name: String?
        var pix_fmt: String?
        var width: Int?
        var height: Int?
        var color_range: String?
        var color_space: String?
        var color_transfer: String?
        var color_primaries: String?
        var chroma_location: String?
    }

    enum State {
        case ready(URL, Probe)
        /// The clip exists but ffprobe reads something else than the case asks for.
        case invalid(URL, Probe, [String])
        /// ffmpeg could not make the clip.
        case failed(String)
    }

    /// Makes missing or outdated clips in `directory` (`force` remakes all), in parallel.
    static func prepare(_ cases: [Case], in directory: URL, frame: Int, force: Bool) -> [String: State] {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: cases.count) { index in
            let testCase = cases[index]
            let state = make(testCase, in: directory, frame: frame, force: force)
            results.set(testCase.id, state)
        }
        return results.all
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [String: State] = [:]

        func set(_ id: String, _ state: State) {
            lock.withLock { states[id] = state }
        }

        var all: [String: State] { lock.withLock { states } }
    }

    private static func make(_ testCase: Case, in directory: URL, frame: Int, force: Bool) -> State {
        let url = directory.appending(path: testCase.fileName)
        let recipeURL = directory.appending(path: "\(testCase.fileName).recipe")
        let count = frameCount(target: frame)
        let arguments = ffmpegArguments(testCase, output: url.path(percentEncoded: false))
        let recipe = (arguments + ["frames=\(count)", "pattern=4"]).joined(separator: " ")
        let exists = FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        if force || !exists || (try? String(contentsOf: recipeURL, encoding: .utf8)) != recipe {
            try? FileManager.default.removeItem(at: url)
            let encoding = Pattern.Encoding(testCase)
            let result = run("ffmpeg", arguments) { input in
                for index in 0..<count {
                    try input.write(contentsOf: Pattern.rawFrame(index, size: testCase.size, encoding: encoding))
                }
            }
            guard result.status == 0, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                return .failed("ffmpeg: \(result.error.split(separator: "\n").suffix(2).joined(separator: " / "))")
            }
            try? recipe.write(to: recipeURL, atomically: true, encoding: .utf8)
        }
        return validate(testCase, url: url)
    }

    // MARK: ffmpeg

    static func ffmpegArguments(_ testCase: Case, output: String) -> [String] {
        let color = testCase.color
        let size = testCase.size
        var arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-f", "rawvideo", "-pix_fmt", "rgb48le", "-s", "\(size.width)x\(size.height)", "-r", "30", "-i", "-",
            "-vf", filter(testCase), "-an",
        ]
        arguments += encoderArguments(testCase)
        if color.signaling != .none {
            arguments += [
                "-color_primaries", color.primaries.ffmpegName, "-color_trc", color.transfer.ffmpegName,
                "-colorspace", color.matrix == .identity ? "rgb" : color.matrix.ffmpegName, "-color_range", color.range.ffmpegName,
            ]
        }
        if color.signalsChromaLocation { arguments += ["-chroma_sample_location", color.chromaLocation.ffmpegName] }
        if [.mp4, .mov].contains(testCase.container), color.signaling == .all { arguments += ["-movflags", "+write_colr"] }
        return arguments + [output]
    }

    /// RGB → Y'CbCr with the case's matrix, range, and chroma siting, then tags the frames (or clears the tags).
    private static func filter(_ testCase: Case) -> String {
        let color = testCase.color
        let range = color.range == .full ? "pc" : "tv"
        let tags = if color.signaling == .none {
            "setparams=color_primaries=unknown:color_trc=unknown:colorspace=unknown:range=tv"
        } else {
            "setparams=color_primaries=\(color.primaries.ffmpegName):color_trc=\(color.transfer.setparamsName)"
                + ":colorspace=\(color.matrix.ffmpegName):range=\(range)"
        }
        if testCase.isRGB { return "format=\(testCase.pixelFormat),\(tags)" }
        // Chroma position in 1/256 luma samples.
        let (horizontal, vertical) = switch color.chromaLocation {
        case .center: (128, 128)
        case .topLeft: (0, 0)
        case .top: (128, 0)
        case .bottomLeft: (0, 256)
        case .bottom: (128, 256)
        default: (0, 128)
        }
        let scale = "scale=out_color_matrix=\(color.matrix.swscaleName):out_range=\(range):out_h_chr_pos=\(horizontal):out_v_chr_pos=\(vertical)"
            + ":flags=accurate_rnd+full_chroma_int"
        // swscale writes gray in full range whatever `out_range` says; take luma from 4:4:4 instead.
        if testCase.isGray {
            let depth = testCase.layout.bitDepth
            return "\(scale),format=yuv444p\(depth > 8 ? "\(depth)le" : ""),extractplanes=y,\(tags)"
        }
        return "\(scale),format=\(testCase.pixelFormat),\(tags)"
    }

    private static let displayColorVolume = "G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1)"

    private static func encoderArguments(_ testCase: Case) -> [String] {
        switch testCase.encoder {
        case .x264:
            // libx264 codes RGB only as libx264rgb, 8-bit.
            return ["-c:v", testCase.isRGB ? "libx264rgb" : "libx264", "-preset", "medium", "-crf", "1", "-g", "12", "-bf", "2"]
        case .x265(let tag):
            var params = "log-level=error:keyint=12:min-keyint=12:bframes=2"
            if testCase.color.hdr10 { params += ":hdr10=1:repeat-headers=1:master-display=\(displayColorVolume):max-cll=1000,400" }
            return ["-c:v", "libx265", "-preset", "fast", "-crf", "2", "-tag:v", tag, "-x265-params", params]
        case .prores(let profile):
            return ["-c:v", "prores_ks", "-profile:v", String(profile), "-vendor", "apl0"]
        case .vp9:
            return ["-c:v", "libvpx-vp9", "-crf", "4", "-b:v", "0", "-g", "12", "-deadline", "good", "-cpu-used", "4", "-row-mt", "1"]
        case .av1:
            return ["-c:v", "libsvtav1", "-crf", "10", "-preset", "8", "-g", "12"]
        case .mpeg2:
            return ["-c:v", "mpeg2video", "-q:v", "2", "-g", "12", "-bf", "2"]
        case .mpeg4:
            return ["-c:v", "mpeg4", "-q:v", "2", "-g", "12"]
        case .mjpeg:
            return ["-c:v", "mjpeg", "-q:v", "2"]
        case .dnxhr:
            return ["-c:v", "dnxhd", "-profile:v", "dnxhr_hq"]
        }
    }

    // MARK: ffprobe

    private static func validate(_ testCase: Case, url: URL) -> State {
        let result = run("ffprobe", [
            "-v", "error", "-select_streams", "v:0", "-of", "json", "-show_entries",
            "stream=codec_name,pix_fmt,width,height,color_range,color_space,color_transfer,color_primaries,chroma_location",
            url.path(percentEncoded: false),
        ])
        struct Output: Decodable { var streams: [Probe] }
        guard result.status == 0, let probe = try? JSONDecoder().decode(Output.self, from: Data(result.output.utf8)).streams.first else {
            return .failed("ffprobe: \(result.error)")
        }
        var problems: [String] = []
        func check(_ field: String, _ actual: String?, _ expected: String) {
            if (actual ?? "unknown") != expected { problems.append("\(field) \(actual ?? "–") ≠ \(expected)") }
        }
        let color = testCase.color
        check("codec", probe.codec_name, testCase.encoder.codec)
        if let format = probe.pix_fmt {
            let actual = PixelLayout.parse(format), expected = testCase.layout
            // FFmpeg's H.264 decoder outputs 4:0:0 as 4:2:0 with neutral chroma.
            let grayAs420 = testCase.isGray && testCase.encoder == .x264 && actual.chroma == .yuv420
            if !grayAs420, actual.chroma != expected.chroma || actual.bitDepth != expected.bitDepth {
                problems.append("pix_fmt \(format) ≠ \(testCase.pixelFormat)")
            }
        }
        if probe.width != testCase.size.width || probe.height != testCase.size.height { problems.append("size") }
        // Unsignaled range is limited.
        check("range", probe.color_range == "unknown" ? "tv" : probe.color_range ?? "tv", color.range == .full ? "pc" : "tv")
        if color.signaling == .none {
            for (field, value) in [("primaries", probe.color_primaries), ("transfer", probe.color_transfer), ("matrix", probe.color_space)] {
                check(field, value, "unknown")
            }
        } else {
            check("primaries", probe.color_primaries, color.primaries.ffmpegName)
            check("transfer", probe.color_transfer, color.transfer.setparamsName)
            check("matrix", probe.color_space, color.matrix.ffmpegName)
        }
        if color.signalsChromaLocation { check("chroma location", probe.chroma_location, color.chromaLocation.ffmpegName) }
        return problems.isEmpty ? .ready(url, probe) : .invalid(url, probe, problems)
    }

    // MARK: Process

    struct RunResult {
        var status: Int32
        var output: String
        var error: String
    }

    /// Runs a Homebrew tool; `input` writes its stdin. stderr goes through a file, so a chatty tool never blocks.
    static func run(_ tool: String, _ arguments: [String], input: ((FileHandle) throws -> Void)? = nil) -> RunResult {
        let process = Process()
        let candidates = ["/opt/homebrew/bin/\(tool)", "/usr/local/bin/\(tool)"]
        process.executableURL = URL(filePath: candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0])
        process.arguments = arguments
        let errorURL = FileManager.default.temporaryDirectory.appending(path: "format-matrix-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: errorURL.path(percentEncoded: false), contents: nil)
        defer { try? FileManager.default.removeItem(at: errorURL) }
        let output = Pipe()
        let stdin = Pipe()
        guard let errorHandle = try? FileHandle(forWritingTo: errorURL) else { return RunResult(status: -1, output: "", error: "no log file") }
        process.standardError = errorHandle
        process.standardOutput = output
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do {
            try process.run()
        } catch {
            return RunResult(status: -1, output: "", error: "\(tool): \(error.localizedDescription) (brew install ffmpeg)")
        }
        // Read stdout concurrently, so a large probe cannot fill the pipe.
        nonisolated(unsafe) var collected = Data()
        let reader = DispatchQueue(label: "FormatMatrix.stdout")
        let group = DispatchGroup()
        group.enter()
        reader.async {
            collected = output.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if let input {
            // A tool that exits early closes the pipe; the write then throws instead of raising.
            try? input(stdin.fileHandleForWriting)
            try? stdin.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        group.wait()
        try? errorHandle.close()
        let error = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
        return RunResult(
            status: process.terminationStatus,
            output: String(decoding: collected, as: UTF8.self),
            error: error.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

// MARK: FFmpeg names

extension ColorPrimaries {
    var ffmpegName: String {
        switch self {
        case .unspecified: "unknown"
        case .ebu3213: "ebu3213"
        default: rawValue
        }
    }
}

extension TransferCharacteristics {
    var ffmpegName: String {
        switch self {
        case .unspecified: "unknown"
        case .iec61966_2_4: "iec61966-2-4"
        case .bt1361: "bt1361e"
        case .srgb: "iec61966-2-1"
        case .bt2020_10: "bt2020-10"
        case .bt2020_12: "bt2020-12"
        case .aribStdB67: "arib-std-b67"
        default: rawValue
        }
    }
}

extension TransferCharacteristics {
    /// `setparams` and ffprobe know γ2.2 and γ2.8 only by their BT.470 names.
    var setparamsName: String {
        switch self {
        case .gamma22: "bt470m"
        case .gamma28: "bt470bg"
        default: ffmpegName
        }
    }
}

extension MatrixCoefficients {
    var ffmpegName: String {
        switch self {
        case .identity: "gbr"
        case .unspecified: "unknown"
        case .bt2020NCL: "bt2020nc"
        case .bt2020CL: "bt2020c"
        case .chromaDerivedNCL: "chroma-derived-nc"
        case .chromaDerivedCL: "chroma-derived-c"
        default: rawValue
        }
    }

    /// swscale's `out_color_matrix`.
    var swscaleName: String {
        switch self {
        case .bt470bg: "bt470"
        case .bt2020NCL, .bt2020CL: "bt2020"
        case .fcc, .smpte170m, .smpte240m: rawValue
        default: "bt709"
        }
    }
}

extension ColorRange {
    var ffmpegName: String { self == .full ? "pc" : "tv" }
}

extension ChromaLocation {
    var ffmpegName: String {
        switch self {
        case .topLeft: "topleft"
        case .bottomLeft: "bottomleft"
        case .unspecified: "unspecified"
        default: rawValue
        }
    }
}
