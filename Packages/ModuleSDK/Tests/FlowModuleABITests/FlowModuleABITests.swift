import CoreVideo
import FlowModuleABI
import Foundation
import Metal
import Testing

struct FlowModuleABITests {
    static let header = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../Sources/FlowModuleABI/include/flow_module.h")
        .standardizedFileURL

    /// A module's translation unit: an entry point that fills the module, a Metal 4 node's and a filter node's encode,
    /// which use the Metal types in Objective-C, and a sampler's prepare.
    static let entry = """
    #include "flow_module.h"
    static void encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
        (void)ctx;
    #ifdef __OBJC__
        id<MTLTexture> target = pass->scratch_count > 0 ? pass->scratch[0] : pass->output;
        MTLSize size = MTLSizeMake(target.width, target.height, 1);
        [encoder dispatchThreads:size threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    #else
        (void)encoder;
        (void)pass;
    #endif
    }
    FlowMetal4Node node = {sizeof(FlowMetal4Node), NULL, encode, NULL};
    static int32_t prepare(void *ctx, FlowMTLDevice device, FlowMetal4SamplerFunction *function, FlowError *error) {
        (void)ctx;
        (void)device;
        (void)error;
        function->name = FLOW_STR("sample");
        return FLOW_OK;
    }
    FlowMetal4Sampler sampler = {sizeof(FlowMetal4Sampler), prepare, NULL, NULL};
    static void encode_frame(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4FramePass *pass) {
        (void)ctx;
    #ifdef __OBJC__
        id<MTLTexture> plane = pass->output_count > 0 ? pass->output[0] : pass->window[0]->planes[0];
        [encoder dispatchThreads:MTLSizeMake(plane.width, plane.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    #else
        (void)encoder;
        (void)pass;
    #endif
    }
    static const uint32_t formats[] = {FLOW_PIXEL_FORMAT_NV12};
    FlowMetal4FilterNode filter = {sizeof(FlowMetal4FilterNode), formats, 1, NULL, encode_frame, NULL, 1, FLOW_FRAME_WINDOW_MAX, 1};
    static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_VIDEO_DECODER)};
    int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
        (void)host;
        (void)error;
        module->uses = uses;
        module->use_count = 1;
        return FLOW_OK;
    }
    FlowModuleEntry entry = flow_module_v0;
    """

    @Test(arguments: [
        ["clang", "-x", "c", "-std=c11"],
        ["clang++", "-x", "c++", "-std=c++11"],
        ["clang", "-x", "objective-c", "-fobjc-arc"],
        ["clang", "-x", "objective-c", "-fno-objc-arc"],
        ["clang++", "-x", "objective-c++", "-fobjc-arc"],
    ])
    func compilesPedantically(_ language: [String]) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "entry.c")
        try Self.entry.write(to: source, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = language + [
            "-fsyntax-only", "-pedantic", "-Werror", "-Wall", "-Wextra",
            "-I", Self.header.deletingLastPathComponent().path, source.path,
        ]
        let output = Pipe()
        process.standardError = output
        try process.run()
        let diagnostics = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(diagnostics)")
    }

    /// Every struct but FlowStr and FlowTime starts with `uint32_t size`, so it can grow.
    @Test func structsStartWithSize() throws {
        let text = try String(contentsOf: Self.header, encoding: .utf8)
        let structs = text.matches(of: /typedef struct (\w+) \{\n\s*([^\n]+)\n/)
        #expect(structs.count > 20)
        for match in structs where !["FlowStr", "FlowTime"].contains(match.output.1) {
            #expect(match.output.2 == "uint32_t size;", "\(match.output.1)")
        }
    }

    /// SDK/abi/layout.json without field offsets: Swift cannot look a field up by name.
    struct LayoutSnapshot: Decodable {
        let abiMajor: Int32
        let structs: [String: StructLayout]
    }

    struct StructLayout: Decodable, Equatable {
        /// The C struct's tag, which Swift names it after.
        let tag: String
        let size: Int
        let alignment: Int
        let fields: [Field]
    }

    struct Field: Decodable, Equatable {
        let name: String
    }

    /// Every struct of flow_module.h as Swift imports it.
    static let swiftLayouts = Dictionary(uniqueKeysWithValues: ([
        FlowStr(), FlowTime(), FlowError(), FlowHost(), FlowHDRMetadata(), FlowVideoFormat(), FlowAudioFormat(),
        FlowSubtitleFormat(), FlowTrack(), FlowAttachment(), FlowPacket(), FlowVideoFrame(), FlowMediaSource(),
        FlowMediaSourceFactory(), FlowMediaOpener(), FlowDemuxer(), FlowDemuxerFactory(), FlowFrameSink(), FlowVideoDecoder(),
        FlowVideoDecoderConfiguration(), FlowVideoDecoderFactory(), FlowPCMFormat(), FlowPCMSink(), FlowAudioDecoder(),
        FlowAudioDecoderConfiguration(), FlowAudioDecoderFactory(), FlowASSEvent(), FlowBitmapRect(), FlowBitmapEvent(),
        FlowSubtitleEventSink(), FlowSubtitleDecoder(), FlowSubtitleDecoderFactory(), FlowNodeSpec(), FlowScratchTexture(),
        FlowNodeTextures(), FlowDisplayNode(), FlowMetal4NodeTexture(), FlowMetal4NodePass(), FlowMetal4Node(),
        FlowMetal4SamplerFunction(), FlowMetal4Sampler(), FlowStreamSpec(), FlowFrameNode(), FlowMetal4WindowFrame(),
        FlowMetal4FramePass(), FlowMetal4FilterNode(), FlowNodeSink(), FlowNodeType(), FlowComponentInfo(), FlowComponentRegistry(), FlowModule(),
    ] as [Any]).map { swiftLayout($0) })

    static func swiftLayout<T>(_ value: T) -> (String, StructLayout) {
        let fields = Mirror(reflecting: value).children.map { Field(name: $0.label ?? "") }
        let layout = StructLayout(tag: "\(T.self)", size: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment, fields: fields)
        return (layout.tag.replacing(/_r[0-9]+$/, with: ""), layout)
    }

    /// Swift imports each struct as layout.json (SDK/abi/tools/dump-layout) records it.
    @Test func swiftMatchesTheLayoutSnapshot() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "layout.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snapshot = try decoder.decode(LayoutSnapshot.self, from: Data(contentsOf: url))
        #expect(snapshot.abiMajor == FLOW_MODULE_ABI_MAJOR)
        // The Shader ABI's FlowFrameInfo is not part of FlowModuleABI.
        let expected = snapshot.structs.filter { $0.key != "FlowFrameInfo" }
        #expect(Self.swiftLayouts.keys.sorted() == expected.keys.sorted())
        for (name, layout) in expected {
            #expect(Self.swiftLayouts[name] == layout, "\(name)")
        }
    }

    /// Modules built with `_r1`, whose `size` these offsets are, never have the fields added in `_r2` within it.
    @Test func windowFieldsStartAfterTheFirstRevision() {
        #expect(MemoryLayout<FlowMetal4FilterNode>.offset(of: \.frames_before) == 48)
        #expect(MemoryLayout<FlowMetal4FramePass>.offset(of: \.window) == 40)
    }

    @Test func capabilitiesAreDomainAndComponent() {
        let capabilities = [
            FLOW_CAP_MEDIA_SOURCE, FLOW_CAP_MEDIA_DEMUXER, FLOW_CAP_VIDEO_DECODER, FLOW_CAP_AUDIO_DECODER,
            FLOW_CAP_SUBTITLE_DECODER, FLOW_CAP_DISPLAY_NODE, FLOW_CAP_DISPLAY_NODE_METAL4, FLOW_CAP_DISPLAY_NODE_STATE,
            FLOW_CAP_DISPLAY_SAMPLER_METAL4, FLOW_CAP_VOCABULARY_PROPERTY, FLOW_CAP_NODE_TYPE,
            FLOW_CAP_FRAME_NODE, FLOW_CAP_FRAME_NODE_METAL4, FLOW_CAP_FRAME_NODE_WINDOW,
        ]
        for capability in capabilities {
            #expect(capability.wholeMatch(of: /[a-z]+(\.[a-z0-9-]+){1,2}/) != nil, "\(capability)")
        }
        #expect(Set(capabilities).count == capabilities.count)
    }

    @Test(arguments: [
        (FLOW_PIXEL_FORMAT_NV12, "420v"), (FLOW_PIXEL_FORMAT_P010, "x420"), (FLOW_PIXEL_FORMAT_NV16, "422v"),
        (FLOW_PIXEL_FORMAT_P210, "x422"), (FLOW_PIXEL_FORMAT_NV24, "444v"), (FLOW_PIXEL_FORMAT_P410, "x444"),
        (FLOW_PIXEL_FORMAT_GRAY, "L008"), (FLOW_PIXEL_FORMAT_GRAY10, "L010"), (FLOW_PIXEL_FORMAT_YUV420P, "y420"),
        (FLOW_PIXEL_FORMAT_YUV422P, "Fy22"), (FLOW_PIXEL_FORMAT_YUV444P, "Fy44"), (FLOW_PIXEL_FORMAT_YUV420P10, "Fx20"),
        (FLOW_PIXEL_FORMAT_YUV422P10, "Fx22"), (FLOW_PIXEL_FORMAT_YUV444P10, "Fx44"),
    ])
    func pixelFormatIsItsFourCC(_ format: UInt32, _ fourCC: String) {
        #expect(format == fourCC.utf8.reduce(0) { $0 << 8 | UInt32($1) })
    }

    @Test func pixelFormatsAreCoreVideoTypes() {
        #expect(FLOW_PIXEL_FORMAT_NV12 == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P010 == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_NV16 == kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P210 == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_NV24 == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P410 == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_GRAY == kCVPixelFormatType_OneComponent8)
        #expect(FLOW_PIXEL_FORMAT_GRAY10 == kCVPixelFormatType_OneComponent10)
        #expect(FLOW_PIXEL_FORMAT_YUV420P == kCVPixelFormatType_420YpCbCr8Planar)
    }

    @Test func swiftSeesTheABI() {
        #expect(FLOW_MODULE_ABI_MAJOR == 0)
        // Swift defines the entry with @_cdecl, so it sees only the pointer type.
        let entry: FlowModuleEntry? = nil
        #expect(entry == nil)
    }

    /// Swift imports the Objective-C Metal types: unretained in fields, protocol existentials in parameters.
    @Test func swiftSeesTheMetalTypes() {
        let texture: Unmanaged<any MTLTexture>? = FlowMetal4NodePass().input
        // A pointer to unretained references imports as strong ones, which have the same layout.
        let scratch: UnsafePointer<(any MTLTexture)?>? = FlowMetal4NodePass().scratch
        let prepare: (@convention(c) (UnsafeMutableRawPointer?, (any MTLDevice)?, UnsafeMutablePointer<FlowError>?) -> Int32)? =
            FlowMetal4Node().prepare
        let residency: (@convention(c) (UnsafeMutableRawPointer?) -> (any MTLResidencySet)?)? = FlowMetal4Node().residency_set
        let library: Unmanaged<any MTLLibrary>? = FlowMetal4SamplerFunction().library
        let constants: Unmanaged<MTLFunctionConstantValues>? = FlowMetal4SamplerFunction().constants
        let planes: UnsafePointer<(any MTLTexture)?>? = FlowMetal4FramePass().input
        #expect(texture == nil && scratch == nil && prepare == nil && residency == nil && library == nil && constants == nil && planes == nil)
    }
}
