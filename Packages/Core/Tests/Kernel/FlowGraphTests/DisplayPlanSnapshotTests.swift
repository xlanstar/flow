import FlowGraph

// Update goldens: FLOW_UPDATE_GOLDEN=1 swift test --package-path Packages/Core --filter "DisplayPlanSnapshotTests|ColorApproximationTests"
import FlowMedia
import FlowModuleAPI
import FlowPlayerAPI
import Foundation
import Testing

/// Minimal Display Graph matrix (PERF-06): every case must be one pass.
struct DisplayPlanSnapshotTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var format: VideoPixelFormat
        var scale: (name: String, numerator: Int, denominator: Int)
        var rotation: Rotation
        /// HDR10 on an EDR display.
        var pq = false
        /// R'G'B' (the identity matrix), full range.
        var rgb = false
        /// An SDR image (thumbnail) instead of a presenter.
        var image = false
        /// `adjustment` instead of neutral.
        var adjusted = false
        /// Overlays attached.
        var overlay = false
        /// `render.tonemap`.
        var toneMapper = "auto"
        /// An SDR display (headroom 1) instead of EDR.
        var sdrDisplay = false
        /// `render.dither`; images (thumbnails) never dither.
        var dither = "auto"

        var name: String {
            let toneMap = toneMapper == "auto" ? "" : "-\(toneMapper)\(sdrDisplay ? "-sdr" : "")"
            let dither = dither == "auto" ? "" : "-dither-\(dither)"
            return "\(format.name)\(pq ? "-pq" : "")\(rgb ? "-gbr" : "")\(image ? "-image" : "")\(adjusted ? "-adjusted" : "")\(overlay ? "-overlay" : "")"
                + "\(toneMap)\(dither)-\(scale.name)-r\(rotation.degrees)"
        }
        var testDescription: String { name }
    }

    static let source = PixelSize(width: 1920, height: 1080)
    /// Every adjustment off neutral, so the golden shows each value.
    static let adjustment = UserColorAdjustment(brightness: 10, contrast: -20, saturation: 30, gamma: 50)

    static let cases: [Case] = [VideoPixelFormat.nv12, .p010].flatMap { format in
        [("1x", 1, 1), ("up2x", 2, 1), ("down2-3x", 2, 3)].flatMap { scale in
            [Rotation.none, .clockwise90].map { Case(format: format, scale: scale, rotation: $0) }
        }
    } + [
        Case(format: .p010, scale: ("1x", 1, 1), rotation: .none, pq: true),
        Case(format: .p210, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .nv24, scale: ("1x", 1, 1), rotation: .none),
        // HEVC 4:4:4 10-bit and ProRes 4444.
        Case(format: .p410, scale: ("1x", 1, 1), rotation: .none),
        // HEVC RGB from VideoToolbox: G, B, R in the planes.
        Case(format: .nv24, scale: ("1x", 1, 1), rotation: .none, rgb: true),
        // Monochrome H.264 / HEVC.
        Case(format: .gray, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .gray10, scale: ("1x", 1, 1), rotation: .none),
        // Software decoders' three planes.
        Case(format: .yuv420p, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .yuv422p, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .yuv444p, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .yuv420p10, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .yuv420p10, scale: ("1x", 1, 1), rotation: .none, pq: true),
        Case(format: .yuv422p10, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .yuv444p10, scale: ("1x", 1, 1), rotation: .none),
        // 12-bit and low-aligned luma from software decoders, and ProRes's 16 bits: dithered into 10-bit drawables.
        Case(format: .yuv420p12, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .gray10le, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .p216, scale: ("1x", 1, 1), rotation: .none),
        Case(format: .p416, scale: ("1x", 1, 1), rotation: .none),
        // Software decoders' RGB.
        Case(format: .gbrp, scale: ("1x", 1, 1), rotation: .none, rgb: true),
        Case(format: .gbrp10, scale: ("1x", 1, 1), rotation: .none, rgb: true),
        Case(format: .nv12, scale: ("down2-3x", 2, 3), rotation: .none, image: true),
        Case(format: .p010, scale: ("down2-3x", 2, 3), rotation: .none, pq: true, image: true),
        Case(format: .nv12, scale: ("1x", 1, 1), rotation: .none, adjusted: true),
        Case(format: .p010, scale: ("1x", 1, 1), rotation: .none, pq: true, adjusted: true),
        Case(format: .nv12, scale: ("down2-3x", 2, 3), rotation: .none, overlay: true),
        Case(format: .p010, scale: ("1x", 1, 1), rotation: .none, pq: true, overlay: true),
        // The graph's tone mapping (render.tonemap): to the headroom in extended linear Display P3, or to SDR white.
        Case(format: .p010, scale: ("1x", 1, 1), rotation: .none, pq: true, toneMapper: "bt2390"),
        Case(format: .p010, scale: ("down2-3x", 2, 3), rotation: .none, pq: true, overlay: true, toneMapper: "bt2390"),
        Case(format: .p010, scale: ("1x", 1, 1), rotation: .none, pq: true, toneMapper: "bt2390", sdrDisplay: true),
        // render.dither: ordered asked for on Minimal, and none on an adjusted picture (auto dithers it).
        Case(format: .nv12, scale: ("1x", 1, 1), rotation: .none, dither: "ordered"),
        Case(format: .nv12, scale: ("1x", 1, 1), rotation: .none, adjusted: true, dither: "no"),
    ]

    @Test(arguments: cases)
    func matchesGolden(_ testCase: Case) throws {
        let compiled = try DisplayGraph.compile(Self.input(for: testCase))
        #expect(compiled.plan.passes.count == 1)
        #expect(compiled.cost.passCount == 1)
        #expect(compiled.plan.textures.isEmpty)
        #expect(PlanInvariants.violations(of: compiled.plan).isEmpty)

        try Self.expectGolden(Self.encode(compiled), named: testCase.name)
    }

    /// Multi-pass plans with modules' nodes (docs/architecture/rendering.md#hook-points), down 2/3 into 1280×720.
    struct NodeCase: Sendable, CustomTestStringConvertible {
        var name: String
        var nodes: [StubNode]
        var rotation = Rotation.none
        var overlay = false
        var output = PixelSize(width: 1280, height: 720)
        var pq = false
        var scaleLight = ScaleLight.auto
        var toneMapper = ToneMapChoice.auto

        var testDescription: String { name }
    }

    static let nodeCases: [NodeCase] = [
        NodeCase(name: "nv12-main-down2-3x-r0", nodes: [StubNode("invert", at: .main)]),
        // ADR 25: the overlay pass also writes OUTPUT; a new overlay redraws from it.
        NodeCase(name: "nv12-main-overlay-down2-3x-r0", nodes: [StubNode("invert", at: .main)], overlay: true),
        NodeCase(
            name: "nv12-scale-scaled-overlay-down2-3x-r90",
            nodes: [StubNode("sharpen", at: .scaled), StubNode.scaler()],
            rotation: .clockwise90,
            overlay: true
        ),
        // `render.scale-light` auto (docs/architecture/rendering.md#built-in-steps): sigmoid upscaling.
        NodeCase(name: "nv12-scale-up2x-r0", nodes: [StubNode.scaler()], output: PixelSize(width: 3840, height: 2160)),
        // PQ downscales in gamma light: no linearization.
        NodeCase(name: "p010-pq-scale-down2-3x-r0", nodes: [StubNode.scaler()], pq: true),
        // Samplers: the fetch of a pass the steps after it join; at scale, the scale step's filter.
        NodeCase(name: "nv12-sampler-up2x-r0", nodes: [StubNode.sampler()], output: PixelSize(width: 3840, height: 2160)),
        NodeCase(name: "p010-pq-sampler-down2-3x-r0", nodes: [StubNode.sampler()], pq: true),
        NodeCase(
            name: "nv12-sampler-scaled-overlay-down2-3x-r90",
            nodes: [StubNode("sharpen", at: .scaled, isSampler: true), StubNode.sampler()],
            rotation: .clockwise90,
            overlay: true
        ),
        // Planes in one and two channels, and a saved texture one of them binds.
        NodeCase(name: "nv12-planes-saved-down2-3x-r0", nodes: [
            StubNode("luma", at: .plane(.luma)),
            StubNode("statistics", at: .plane(.luma), savedTexture: DisplayTextureName("STATISTICS")),
            StubNode("chroma", at: .plane(.chroma), bindings: [DisplayTextureName("STATISTICS")]),
        ]),
        // A tone mapper in its own pass, between the picture made display-linear and the encoding.
        NodeCase(name: "p010-pq-tonemap-down2-3x-r0", nodes: [StubNode("hable", at: .tonemap)], pq: true, toneMapper: .node("hable")),
        // A scaler in linear light: the graph tone maps after it without going back to PQ.
        NodeCase(
            name: "p010-pq-scale-bt2390-down2-3x-r0",
            nodes: [StubNode.scaler()],
            pq: true,
            scaleLight: .linear,
            toneMapper: .bt2390
        ),
    ]

    @Test(arguments: nodeCases)
    func matchesNodeGolden(_ testCase: NodeCase) throws {
        let input = DisplayGraphInput(
            source: StreamSpec(
                size: Self.source,
                pixelFormat: testCase.pq ? .p010 : .nv12,
                color: testCase.pq
                    ? ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft)
                    : ColorInfo(range: .limited),
                geometry: FrameGeometry(rotation: testCase.rotation)
            ),
            options: RenderOptions(scaleLight: testCase.scaleLight, toneMapper: testCase.toneMapper),
            outputSize: testCase.output,
            headroom: testCase.pq ? 4 : 1,
            overlay: testCase.overlay
        )
        let compiled = try DisplayGraph.compile(input, nodes: DisplayNodes(runtime: StubNode.runtime, nodes: testCase.nodes))
        #expect(compiled.skipped.isEmpty)
        #expect(compiled.nodes.count == testCase.nodes.count)
        // The first pass reads the source planes; a node runs alone in its pass, a sampler starts one.
        #expect(compiled.plan.passes.count > 1, "A one-pass plan runs no nodes")
        #expect(PlanInvariants.violations(of: compiled.plan, nodes: compiled.nodes).isEmpty)
        try Self.expectGolden(Self.encode(compiled), named: testCase.name)
    }

    /// Compares `json` with `Golden/<name>.json`, or rewrites it under `FLOW_UPDATE_GOLDEN=1`.
    static func expectGolden(_ json: String, named name: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        if ProcessInfo.processInfo.environment["FLOW_UPDATE_GOLDEN"] == "1" {
            let directory = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Golden")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try json.write(to: directory.appending(path: "\(name).json"), atomically: true, encoding: .utf8)
            return
        }
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Golden"),
            "Missing golden \(name).json; see the update command at the top of this file",
            sourceLocation: sourceLocation
        )
        let golden = try canonical(Data(contentsOf: url))
        #expect(json == golden, "Differs from Golden/\(name).json:\n\(diff(from: golden, to: json))", sourceLocation: sourceLocation)
    }

    static func input(for testCase: Case) -> DisplayGraphInput {
        let geometry = FrameGeometry(rotation: testCase.rotation)
        let display = geometry.displaySize(for: source)
        let output = PixelSize(
            width: display.width * testCase.scale.numerator / testCase.scale.denominator,
            height: display.height * testCase.scale.numerator / testCase.scale.denominator
        )
        let capability: OutputCapability = testCase.image ? .sdr : .compositor
        let adjustment = testCase.adjusted ? adjustment : .neutral
        // As ThumbnailWorker.
        let dither = testCase.image ? .no : DitherChoice(testCase.dither)
        guard testCase.pq else {
            return DisplayGraphInput(
                source: StreamSpec(
                    size: source,
                    pixelFormat: testCase.format,
                    color: testCase.rgb ? ColorInfo(matrix: .identity, range: .full) : ColorInfo(range: .limited),
                    geometry: geometry
                ),
                options: RenderOptions(adjustment: adjustment, dither: dither),
                outputSize: output,
                capability: capability,
                overlay: testCase.overlay
            )
        }
        return DisplayGraphInput(
            source: StreamSpec(
                size: source,
                pixelFormat: testCase.format,
                color: ColorInfo(primaries: .bt2020, transfer: .smpte2084, matrix: .bt2020NCL, range: .limited, chromaLocation: .topLeft),
                hdr: HDRMetadata(displayLuminance: 0.0001...1000, maxCLL: 1000, maxFALL: 400),
                geometry: geometry
            ),
            options: RenderOptions(adjustment: adjustment, toneMapper: ToneMapChoice(testCase.toneMapper), dither: dither),
            outputSize: output,
            headroom: testCase.sdrDisplay ? 1 : 4,
            capability: capability,
            overlay: testCase.overlay
        )
    }

    /// The plan's fields and its `cost`.
    static func encode(_ compiled: DisplayGraph.Compiled) throws -> String {
        guard case .object(var members) = try CanonicalJSON(reflecting: compiled.plan) else {
            throw EncodingError.invalidValue(compiled.plan, .init(codingPath: [], debugDescription: "Expected an object"))
        }
        members["cost"] = try CanonicalJSON(reflecting: compiled.cost)
        if let redrawCost = compiled.redrawCost {
            members["redrawCost"] = try CanonicalJSON(reflecting: redrawCost)
            members["redrawPasses"] = try CanonicalJSON(reflecting: compiled.plan.redrawPasses)
        }
        return CanonicalJSON.object(members).rendered() + "\n"
    }

    /// Re-renders JSON in the golden format so the comparison ignores key order and whitespace.
    static func canonical(_ data: Data) throws -> String {
        try JSONDecoder().decode(CanonicalJSON.self, from: data).rendered() + "\n"
    }

    /// Changed lines, numbered as in the golden (`-`) and the actual plan (`+`).
    static func diff(from golden: String, to actual: String) -> String {
        let changes = actual.split(separator: "\n").difference(from: golden.split(separator: "\n")).map { change in
            switch change {
            case .remove(let offset, let line, _): (offset, 0, "-\(offset + 1): \(line)")
            case .insert(let offset, let line, _): (offset, 1, "+\(offset + 1): \(line)")
            }
        }
        return changes.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2).joined(separator: "\n")
    }
}

/// JSON tree with its own pretty-printer: `JSONEncoder` whitespace differs between toolchains.
enum CanonicalJSON: Decodable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Self].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: Self].self))
        }
    }

    /// The golden form of a plan value, which is not `Codable` so runtimes compile no encoder for it: pass outputs as
    /// `texture.MAIN` and `target`; formats by name; raw values; `{"case": payload}` for enums with a payload, a tuple
    /// payload by its labels; stored properties of structs, without the `nil` steps of a pass; and the `Encodable` form
    /// of the rest (color types, numbers).
    init(reflecting value: Any) throws {
        switch value {
        case let output as PassOutput:
            self = switch output {
            case .target: .string("target")
            case .texture(let name): .string("texture.\(name)")
            }
        case let format as VideoPixelFormat:
            self = .string(format.name)
        case let value as any Encodable:
            self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
        case let value as any RawRepresentable:
            self = try Self(reflecting: value.rawValue)
        default:
            let mirror = Mirror(reflecting: value)
            switch mirror.displayStyle {
            case .collection:
                self = try .array(mirror.children.map { try Self(reflecting: $0.value) })
            case .enum:
                guard let payload = mirror.children.first, let name = payload.label else {
                    throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "Enum without a raw value or payload"))
                }
                self = try .object([name: Self(reflecting: payload.value)])
            case .struct, .tuple:
                var members: [String: Self] = [:]
                for child in mirror.children {
                    guard let label = child.label else { continue }
                    // Goldens predate bindings and scratch textures: a node pass without them renders as before.
                    if value is NodePass, label == "bindings", (child.value as? [DisplayTextureName])?.isEmpty == true { continue }
                    if value is NodePass, label == "scratch", (child.value as? [ScratchTexture])?.isEmpty == true { continue }
                    // A parameter's `nil` (`Encodable`) stays `null`; a step's is left out.
                    let member = Mirror(reflecting: child.value)
                    if !(child.value is any Encodable), member.displayStyle == .optional {
                        guard let wrapped = member.children.first else { continue }
                        members[label] = try Self(reflecting: wrapped.value)
                    } else {
                        members[label] = try Self(reflecting: child.value)
                    }
                }
                self = .object(members)
            default:
                throw EncodingError.invalidValue(value, .init(codingPath: [], debugDescription: "Unsupported \(type(of: value))"))
            }
        }
    }

    /// Sorted keys, `"key": value`, and scalar arrays on one line.
    func rendered(indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .null: return "null"
        case .bool(let value): return "\(value)"
        case .int(let value): return "\(value)"
        case .double(let value): return "\(value)"
        case .string(let value): return Self.quoted(value)
        case .array(let items) where items.isEmpty: return "[]"
        case .array(let items) where items.allSatisfy(\.isScalar):
            return "[" + items.map { $0.rendered() }.joined(separator: ", ") + "]"
        case .array(let items):
            return "[\n" + items.map { inner + $0.rendered(indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case .object(let members) where members.isEmpty: return "{}"
        case .object(let members):
            let lines = members.sorted { $0.key < $1.key }.map { inner + Self.quoted($0.key) + ": " + $0.value.rendered(indent: inner) }
            return "{\n" + lines.joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    private var isScalar: Bool {
        switch self {
        case .array, .object: false
        default: true
        }
    }

    private static func quoted(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\t": result += "\\t"
            case "\r": result += "\\r"
            case _ where scalar.value < 0x20: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}
