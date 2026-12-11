@_spi(Benchmark) @testable import FlowComposition
@testable import FlowUserShaders
import CoreGraphics
import FlowComponents
import FlowDiagnostics
import FlowEngine
import FlowMedia
@_spi(Benchmark) import FlowMetal
import FlowModuleAPI
import FlowModuleHost
import FlowPlayerAPI
import Foundation
import ImageIO
import IOSurface
import Synchronization
import Testing
import UniformTypeIdentifiers

/// User shaders against mpv (docs/architecture/modules.md#usershaders): each case of `ShaderGoldens/cases.json` draws
/// `clip.mp4`'s first frame through the shipped player offscreen and compares it with the screenshot mpv's gpu-next took
/// of the same shaders (`scripts/make-shader-goldens.py`, which also explains how mpv is set up).
@MainActor
@Suite(
    .serialized,
    .timeLimit(.minutes(2)),
    // Pixels are the same with counters; their players would move the counters StructureTests reads.
    .disabled(if: FlowMetrics.isEnabled, "Runs without --traits Metrics")
)
struct UserShaderGoldenTests {
    nonisolated static let goldens = Bundle.module.url(forResource: "ShaderGoldens", withExtension: nil)
    nonisolated static let cases = (try? ShaderGolden.load(goldens)) ?? []
    /// `scripts/make-shader-goldens.py --popular DIR` renders well-known shaders into DIR; opt in with this variable.
    nonisolated static let popular = ProcessInfo.processInfo.environment["FLOW_POPULAR_SHADERS"].map { URL(filePath: $0, directoryHint: .isDirectory) }
    nonisolated static let popularCases = popular.flatMap { try? ShaderGolden.load($0) } ?? []

    @Test("Each golden's shaders change the picture, so a shader Flow left out would fail")
    func goldensChangeThePicture() throws {
        let directory = try #require(Self.goldens)
        #expect(Self.cases.count > 1)
        for golden in Self.cases where !golden.shaders.isEmpty {
            // The case without shaders drawn the same way: same size, scaler, and light.
            let plainCase = try #require(Self.cases.first { $0.shaders.isEmpty && $0.drawsLike(golden) }, "\(golden.id) has no case without shaders")
            let plain = try ShaderImage(png: directory.appending(path: "\(plainCase.id).png"))
            let image = try ShaderImage(png: directory.appending(path: "\(golden.id).png"))
            try #require(image.width == plain.width && image.height == plain.height, "\(golden.id) and \(plainCase.id) differ in size")
            #expect(ShaderImage.Comparison(image, plain).psnr < golden.minimumPSNR, "\(golden.id)")
        }
    }

    @Test("Flow draws what mpv draws", .requiresMetal4, arguments: cases)
    func matchesMPV(_ golden: ShaderGolden) async throws {
        try await compare(golden, in: #require(Self.goldens))
    }

    @Test("Well-known shaders draw what mpv draws", .enabled(if: Self.popular != nil), .requiresMetal4, arguments: popularCases)
    func popularMatchMPV(_ golden: ShaderGolden) async throws {
        try await compare(golden, in: #require(Self.popular))
    }

    private func compare(_ golden: ShaderGolden, in directory: URL) async throws {
        let reference = try ShaderImage(png: directory.appending(path: "\(golden.id).png"))
        let shaders = golden.shaders.map { directory.appending(path: $0) }
        let drawn = try await ShaderGoldenCapture.draw(
            directory.appending(path: "clip.mp4"),
            shaders: shaders,
            options: golden.propertyOptions,
            scale: golden.scale,
            light: golden.light.flatMap(ScaleLight.init(rawValue:)),
            size: PixelSize(width: reference.width, height: reference.height)
        )
        let comparison = ShaderImage.Comparison(drawn, reference)
        if let png = drawn.pngData() { Attachment.record(png, named: "\(golden.id).flow.png") }
        #expect(
            comparison.psnr >= golden.minimumPSNR,
            "\(golden.id): PSNR \(comparison.psnr) dB, max difference \(comparison.maximum)/255 at \(comparison.worst)"
        )
    }
}

/// One case of a `cases.json`.
struct ShaderGolden: Decodable, Sendable, CustomTestStringConvertible {
    /// A value of mpv's `glsl-shader-opts`.
    enum Option: Decodable, Sendable {
        case number(Double)
        case name(String)

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                self = .number(number)
            } else {
                self = try .name(container.decode(String.self))
            }
        }
    }

    let id: String
    let shaders: [String]
    var options: [String: Option]?
    /// Below it the case fails; 8-bit rounding alone leaves about 50 dB.
    var psnr: Double?
    /// `render.scale`, a scaler mpv has by the same name (`_` for `-`); bilinear without it.
    var scale: String?
    /// `render.scale-light`; gamma without it.
    var light: String?
    /// The window's size in pixels; the video's size without it.
    var output: [Int]?

    var minimumPSNR: Double { psnr ?? 40 }

    /// Draws at the same size with the same scaler and light as `other`.
    func drawsLike(_ other: Self) -> Bool {
        output == other.output && scale == other.scale && light == other.light
    }
    var testDescription: String { id }

    var propertyOptions: PropertyObject {
        PropertyObject((options ?? [:]).map { name, option -> (String, PropertyValue) in
            switch option {
            case .number(let number): (name, .double(number))
            case .name(let value): (name, .string(value))
            }
        })
    }

    static func load(_ directory: URL?) throws -> [ShaderGolden] {
        guard let directory else { return [] }
        return try JSONDecoder().decode([ShaderGolden].self, from: Data(contentsOf: directory.appending(path: "cases.json")))
    }
}

/// R'G'B' code values, 8 bits each.
struct ShaderImage {
    let width: Int
    let height: Int
    /// Red, green, blue per pixel, row by row.
    let codes: [SIMD3<UInt8>]

    struct ShaderImageError: Error, CustomStringConvertible {
        let description: String
    }

    /// The PNG's samples as stored, without color management.
    init(png url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 8, let data = image.dataProvider?.data as Data?
        else { throw ShaderImageError(description: "cannot read \(url.lastPathComponent) as 8-bit") }
        let channels = image.bitsPerPixel / 8
        let alphaFirst = [.first, .premultipliedFirst, .noneSkipFirst].contains(image.alphaInfo)
        width = image.width
        height = image.height
        var codes: [SIMD3<UInt8>] = []
        codes.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let base = y * image.bytesPerRow + x * channels + (alphaFirst ? 1 : 0)
                codes.append(SIMD3(data[base], data[base + 1], data[base + 2]))
            }
        }
        self.codes = codes
    }

    /// A `bgra8Unorm` drawable.
    init(bgra surface: IOSurface) {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        width = surface.width
        height = surface.height
        var codes: [SIMD3<UInt8>] = []
        codes.reserveCapacity(width * height)
        for y in 0..<height {
            let row = surface.baseAddress.advanced(by: y * surface.bytesPerRow)
            for x in 0..<width {
                let word = row.load(fromByteOffset: x * 4, as: UInt32.self)
                codes.append(SIMD3(UInt8(truncatingIfNeeded: word >> 16), UInt8(truncatingIfNeeded: word >> 8), UInt8(truncatingIfNeeded: word)))
            }
        }
        self.codes = codes
    }

    func pngData() -> Data? {
        let bytes = codes.flatMap { [$0.x, $0.y, $0.z] }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 24,
                  bytesPerRow: width * 3,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// PSNR over R'G'B' codes, and the largest difference in one channel.
    struct Comparison {
        var psnr: Double
        var maximum: Int
        /// Where `maximum` is, as (x, y).
        var worst: SIMD2<Int>

        init(_ image: ShaderImage, _ reference: ShaderImage) {
            guard image.width == reference.width, image.height == reference.height else {
                self.init(psnr: 0, maximum: 255, worst: .zero)
                return
            }
            var squared = 0.0, maximum = 0, worst = SIMD2(0, 0)
            for (index, (code, expected)) in zip(image.codes, reference.codes).enumerated() {
                let difference = SIMD3<Int>(truncatingIfNeeded: code) &- SIMD3<Int>(truncatingIfNeeded: expected)
                let squares = difference &* difference
                squared += Double(squares.wrappedSum())
                let largest = max(abs(difference.x), abs(difference.y), abs(difference.z))
                if largest > maximum {
                    maximum = largest
                    worst = SIMD2(index % image.width, index / image.width)
                }
            }
            let mean = squared / Double(3 * image.codes.count)
            self.init(psnr: mean == 0 ? .infinity : 10 * log10(255 * 255 / mean), maximum: maximum, worst: worst)
        }

        private init(psnr: Double, maximum: Int, worst: SIMD2<Int>) {
            self.psnr = psnr
            self.maximum = maximum
            self.worst = worst
        }
    }
}

/// The first frame of a clip through the shipped player on an offscreen display, with user shaders, no dithering.
@MainActor
enum ShaderGoldenCapture {
    struct CaptureError: Error, CustomStringConvertible {
        let description: String
    }

    /// Records the module the player makes, so the test can wait for its types.
    @MainActor
    final class ModuleBox {
        var module: UserShadersModule?
    }

    /// Presentations, counted on a Metal thread.
    final class Presentations: Sendable {
        let count = Atomic<Int>(0)
    }

    static func draw(
        _ clip: URL,
        shaders: [URL],
        options: PropertyObject,
        scale: String? = nil,
        light: ScaleLight? = nil,
        size: PixelSize
    ) async throws -> ShaderImage {
        let storage = FileManager.default.temporaryDirectory.appending(path: "FlowShaderGoldens-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storage) }
        let folder = storage.appending(path: UserShadersModule.id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for shader in shaders where !FileManager.default.fileExists(atPath: folder.appending(path: shader.lastPathComponent).path(percentEncoded: false)) {
            try FileManager.default.copyItem(at: shader, to: folder.appending(path: shader.lastPathComponent))
        }

        let box = ModuleBox()
        // Compiled shaders stay in memory: tests leave the user's caches alone.
        let modules = FlowModules.all.map { entry in
            guard entry.id == UserShadersModule.id else { return entry }
            return ModuleEntry(id: entry.id, name: entry.name) {
                let module = UserShadersModule(cacheDirectory: nil)
                box.module = module
                return module
            }
        }
        let player = try FlowPlayer(
            modules: modules,
            external: [],
            safeMode: false,
            vocabulary: FrontendVocabulary(),
            configuration: EngineConfiguration(),
            required: ComponentKind.required,
            settingsDirectory: nil,
            moduleStorageDirectory: storage
        )
        player.register(OffscreenPresenterFactory())
        let presentations = Presentations()
        let surface = OffscreenSurface(size: size) { _ in presentations.count.wrappingAdd(1, ordering: .releasing) }
        do {
            try player.api.set(.audioMute, to: true)
            try player.api.set(.renderDither, to: "no")
            try player.api.set(.renderScale, to: scale ?? "bilinear")
            try player.api.set(.renderScaleLight, to: light ?? .gamma)
            let entries = Self.entries(shaders, options: options, folder: folder)
            try player.api.set(.renderDisplayNodes, to: entries)
            await box.module?.settle()
            try await player.attach(surface.presentationSurface)
            try await player.api.execute(.load, LoadRequest(clip, paused: true))
            let deadline = ContinuousClock.now + .seconds(10)
            while presentations.count.load(ordering: .acquiring) == 0 || Self.unplaced(entries.count, in: player) != nil {
                guard ContinuousClock.now < deadline else {
                    throw CaptureError(description: "no frame presented with every shader: \(Self.unplaced(entries.count, in: player) ?? "")")
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            // The plan with every shader redraws the paused frame; lets it, and a frame the GPU is still finishing,
            // complete before the read.
            try await Task.sleep(for: .milliseconds(100))
            guard let output = player.api.statistics.video?.output, output.pixelFormat == DisplayPixelFormat.bgra8Unorm.rawValue,
                  let target = surface.presenter?.lastSurface as? IOSurface
            else { throw CaptureError(description: "no bgra8Unorm drawable") }
            let image = ShaderImage(bgra: target)
            await player.shutdown()
            return image
        } catch {
            await player.shutdown()
            throw error
        }
    }

    /// The entries of `render.display-nodes` for `shaders`: mpv's options are for every shader, so each takes those its
    /// `//!PARAM`s have, as settings.json's move.
    private static func entries(_ shaders: [URL], options: PropertyObject, folder: URL) -> [PropertyObject] {
        let moved = UserShaderSettingsMigration.edits(
            [
                UserShaderSettingsMigration.shadersKey: .array(shaders.map { .string($0.lastPathComponent) }),
                UserShaderSettingsMigration.optionsKey: .object(options),
            ],
            shaders: folder
        )
        return moved.first.flatMap { $0.value.flatMap([PropertyObject].init(propertyValue:)) } ?? []
    }

    /// Why the plan does not hold each of `count` entries of `render.display-nodes` at a hook yet, e.g. one being made
    /// or left out; `nil` once it does.
    private static func unplaced(_ count: Int, in player: FlowPlayer) -> String? {
        var placed = Set<Int>()
        var reasons: [String] = []
        for node in player.api.statistics.nodes {
            guard case .display(let hook, let entry?) = node.position else { continue }
            if hook == nil { reasons.append("entry \(entry): \(node.skippedReason ?? "")") } else { placed.insert(entry) }
        }
        return placed.count == count ? nil : "\(placed.count) of \(count) placed; \(reasons)"
    }
}
