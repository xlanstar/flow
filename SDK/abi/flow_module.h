// Flow module ABI: the C interface a third-party module implements and Flow calls, loaded in process from a
// .flowmodule bundle (docs/architecture/modules.md#external-modules). C11, C++, or Objective-C (ARC or not); Swift imports it as
// FlowModuleABI. Names in parentheses are the Swift SDK's.
//
// Rules. ABI 0 is a preview: anything may change in any release.
// - Entry: a module exports flow_module_v<major> for each major it supports; Flow calls the newest it knows.
// - Capabilities: features are FLOW_CAP_* strings. Flow lists its own in FlowHost, the module those it uses in
//   FlowModule.uses; both use only the intersection, and Flow refuses components outside it (FLOW_ERROR_INCOMPATIBLE).
//   Capabilities starting with `x-` carry no stability promise.
// - Structs start with `uint32_t size` and gain fields only at the end, each at or after the struct's previous sizeof.
//   The writer sets `size` to the size it knows; a reader reads only fields that end within it and takes the rest as
//   zero. A field or function added later belongs to a capability: read it only when both sides list the capability,
//   then check `size`, since tail padding can hide a small new field from `size` alone. For a struct the callee fills,
//   the caller zeroes it and sets `size`, and the callee writes only fields within it. FlowStr and FlowTime never
//   change and have no `size`.
// - Tags: a struct with `size` is tagged `<name>_r<N>`, N one more each time its sizeof changes. Swift shares an
//   imported struct's type metadata process-wide by tag, so this gives modules built with another header their own.
//   Write the typedef name (FlowHost), not `struct FlowHost`.
// - Vtables hold `size`, `ctx` (passed back as the first argument), function pointers, and `destroy` for objects the
//   module makes; an optional function the module does not implement is NULL. `destroy` runs once, on any thread unless
//   noted, after every other call returned; the object calls no sink after it returns. A runtime interface
//   (FlowDisplayNode.runtime_interface) has neither `ctx` nor `destroy`: it shares its node's.
// - Values: fixed-width numbers, FlowStr, FlowTime, CF objects, Metal objects (Objective-C protocol types, `void *`
//   elsewhere), and external standard numbers: FourCC, ITU-T H.273 code points, FFmpeg codec names. Media descriptions
//   and the data plane are structs; nothing is allocated for them. The control plane (property values, plans) is UTF-8
//   JSON.
// - Ownership: arguments are valid only during the call unless noted. CF objects follow CF rules: Get borrows,
//   Create and Copy return +1. Metal objects are borrowed (+0): retain one to keep it. Swift errors and C++ exceptions
//   never cross the boundary.
// - Errors: a function that can fail returns FLOW_OK or a FLOW_ERROR_*, and may describe it with FlowHost.error_set.
//   A `FlowError *` argument is never NULL.
// - Threads: each struct or function notes where Flow calls it and whether it may block. A function that completes
//   later takes a completion, called exactly once, on any thread.
//
// A module whose media source opens hello:// URLs (docs/module-sdk.md has it whole; `flow-module test` checks a
// module through Flow's loader):
//
//   static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_MEDIA_SOURCE)};
//
//   static int32_t open_hello(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error) {
//       ... // fill `source`: its size, ctx, and functions
//   }
//
//   static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
//       static const FlowStr schemes[] = {FLOW_STR("hello")};
//       FlowComponentInfo info = {.size = sizeof info, .id = FLOW_STR("com.example.hello.source"), .schemes = schemes,
//                                 .scheme_count = 1};
//       FlowMediaSourceFactory factory = {.size = sizeof factory, .open = open_hello};
//       return registry->register_media_source(registry->ctx, &info, &factory, error);
//   }
//
//   int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
//       module->uses = uses;
//       module->use_count = sizeof uses / sizeof uses[0];
//       module->activate = activate;
//       return FLOW_OK;
//   }
#ifndef FLOW_MODULE_H
#define FLOW_MODULE_H

#include <CoreVideo/CVPixelBuffer.h>
#include <stdint.h>

// Before extern "C": under Objective-C++, Metal's headers hold C++ templates.
#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define FLOW_MODULE_ABI_MAJOR 0

// MARK: Capabilities (`<domain>.<component>[.<feature>]`)

#define FLOW_CAP_MEDIA_SOURCE "media.source"
#define FLOW_CAP_MEDIA_DEMUXER "media.demuxer"
#define FLOW_CAP_VIDEO_DECODER "video.decoder"
#define FLOW_CAP_AUDIO_DECODER "audio.decoder"
#define FLOW_CAP_SUBTITLE_DECODER "subtitle.decoder"
/// FlowComponentRegistry.register_display_node, FlowDisplayNode, FlowNodeSpec, FlowNodeTextures, FlowScratchTexture.
#define FLOW_CAP_DISPLAY_NODE "display.node"
/// FlowMetal4Node, FlowMetal4NodePass, FlowMetal4NodeTexture: nodes whose runtime is FLOW_RUNTIME_METAL4.
#define FLOW_CAP_DISPLAY_NODE_METAL4 "display.node.metal4"
/// FlowNodeTextures.state and state_release, FlowMetal4NodePass.state: a node's state for each plan.
#define FLOW_CAP_DISPLAY_NODE_STATE "display.node.state"
/// FlowMetal4Sampler, FlowMetal4SamplerFunction: FLOW_RUNTIME_METAL4 nodes with "isSampler", whose function Flow links
/// into a pass of its own.
#define FLOW_CAP_DISPLAY_SAMPLER_METAL4 "display.sampler.metal4"
/// FlowComponentRegistry.register_property: properties of the module's own.
#define FLOW_CAP_VOCABULARY_PROPERTY "vocabulary.property"
/// FlowComponentRegistry.register_node_type, FlowNodeType, FlowNodeSink: kinds of nodes users add to a list, each entry
/// with its own arguments.
#define FLOW_CAP_NODE_TYPE "node.type"
/// FLOW_NODE_GRAPH_FRAME, FlowNodeSink.add_frame_node, FlowFrameNode, FlowStreamSpec: Frame Graph nodes of node types.
#define FLOW_CAP_FRAME_NODE "frame.node"
/// FlowMetal4FilterNode, FlowMetal4FramePass: Frame Graph nodes whose runtime is FLOW_RUNTIME_METAL4.
#define FLOW_CAP_FRAME_NODE_METAL4 "frame.node.metal4"
/// FlowMetal4FilterNode.frames_before, frames_after, and passes_input_frames, FlowMetal4FramePass.window and position,
/// and a frame rate `prepare` raises: FLOW_RUNTIME_METAL4 Frame Graph nodes that read neighboring frames.
#define FLOW_CAP_FRAME_NODE_WINDOW "frame.node.window"

// MARK: Values

/// UTF-8 text, not NUL-terminated. Empty (`data` may be NULL) also means none where the value is optional.
typedef struct FlowStr {
    const char *data;
    uint64_t length;
} FlowStr;

/// A FlowStr of a string literal, as an argument or an initializer, e.g.
/// `static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_VIDEO_DECODER)};`.
#ifdef __cplusplus
#define FLOW_STR(literal) (FlowStr{(literal), sizeof(literal) - 1})
#else
#define FLOW_STR(literal) ((FlowStr){(literal), sizeof(literal) - 1})
#endif

/// `value / timescale` seconds (MediaTime). `timescale` 0 means none.
typedef struct FlowTime {
    int64_t value;
    int32_t timescale;
} FlowTime;

/// Metal objects: protocol types in Objective-C, `void *` elsewhere (with metal-cpp, cast to `MTL::Device *` and so on).
#ifdef __OBJC__
typedef __unsafe_unretained id<MTLDevice> FlowMTLDevice;
typedef __unsafe_unretained id<MTLTexture> FlowMTLTexture;
typedef __unsafe_unretained id<MTL4ComputeCommandEncoder> FlowMTL4ComputeCommandEncoder;
typedef __unsafe_unretained id<MTLResidencySet> FlowMTLResidencySet;
typedef __unsafe_unretained id<MTLLibrary> FlowMTLLibrary;
typedef __unsafe_unretained MTLFunctionConstantValues *FlowMTLFunctionConstantValues;
#else
typedef void *FlowMTLDevice;
typedef void *FlowMTLTexture;
typedef void *FlowMTL4ComputeCommandEncoder;
typedef void *FlowMTLResidencySet;
typedef void *FlowMTLLibrary;
typedef void *FlowMTLFunctionConstantValues;
#endif

// MARK: Errors

#define FLOW_OK 0
/// Not an error: FlowDemuxer.read_packet at the end of the stream.
#define FLOW_END_OF_STREAM 1
#define FLOW_ERROR_FAILED (-1)
/// FlowVideoDecoder.decode or drain: the decoder recovered (e.g. rebuilt its session) but lost its reference frames;
/// Flow keeps it, flushes it, and decodes again from a keyframe.
#define FLOW_ERROR_RESET_REQUIRED (-2)
/// Registering an id that is already registered.
#define FLOW_ERROR_DUPLICATE (-3)
/// The module was deactivated, e.g. a FlowComponentRegistry kept past `deactivate`.
#define FLOW_ERROR_REVOKED (-4)
/// A capability is missing from Flow or from FlowModule.uses.
#define FLOW_ERROR_INCOMPATIBLE (-5)

/// Why a call failed. Starts zeroed; only FlowHost.error_set writes it. Flow frees the message of an error it passed;
/// the module frees one it passed to Flow with FlowHost.error_clear.
typedef struct FlowError_r1 {
    uint32_t size;
    /// A short English phrase for logs and the error the user sees.
    FlowStr message;
} FlowError;

// MARK: Host

/// A host-counted reference to a module's object, e.g. FlowPacket.owner.
typedef struct FlowRef FlowRef;

#define FLOW_LOG_DEBUG 0
#define FLOW_LOG_INFO 1
#define FLOW_LOG_DEFAULT 2
#define FLOW_LOG_ERROR 3
#define FLOW_LOG_FAULT 4

/// What Flow gives a module; valid for the life of the process. Every function may be called on any thread.
typedef struct FlowHost_r1 {
    uint32_t size;
    void *ctx;
    /// FLOW_CAP_* Flow implements.
    const FlowStr *capabilities;
    uint32_t capability_count;
    /// Writes `message` to Flow's log at a FLOW_LOG_* level, under the module's id.
    void (*log)(void *ctx, int32_t level, FlowStr message);
    /// Copies `message` into `error`, replacing a message set before.
    void (*error_set)(void *ctx, FlowError *error, FlowStr message);
    /// A reference of count 1 to `object`; `release(object)` runs on any thread when the count drops to 0. Call it only
    /// during a call from Flow or while an object Flow holds is alive, never after FlowModule.destroy may have run.
    FlowRef *(*ref_make)(void *ctx, void *object, void (*release)(void *object));
    void (*ref_retain)(void *ctx, FlowRef *ref);
    void (*ref_release)(void *ctx, FlowRef *ref);
    /// Frees the message Flow set in `error` and zeroes it: for an error the module passed to a function of Flow's.
    void (*error_clear)(void *ctx, FlowError *error);
    /// From the first FlowModule.activate on: the module's own directory for files, made on the first call, as a path
    /// valid for the life of the process. Fails where Flow keeps no files for modules.
    int32_t (*storage_directory)(void *ctx, FlowStr *path, FlowError *error);
    /// The bundle's Contents/Resources/ (e.g. a metallib) as a path valid for the life of the process. Fails if the
    /// bundle has none.
    int32_t (*resources_directory)(void *ctx, FlowStr *path, FlowError *error);
    /// The manifest's id, valid for the life of the process. Every FlowComponentInfo.id starts with it and a dot, e.g.
    /// `com.example.av1.decoder`; registering any other fails.
    FlowStr module_id;
} FlowHost;

// MARK: Media descriptions

#define FLOW_CHROMA_UNKNOWN 0
#define FLOW_CHROMA_MONOCHROME 1
#define FLOW_CHROMA_SUBSAMPLED 2

#define FLOW_COLOR_RANGE_LIMITED 0
#define FLOW_COLOR_RANGE_FULL 1
#define FLOW_CHROMA_LOCATION_UNSPECIFIED 255

/// Static HDR metadata: SMPTE ST 2086 mastering display and CTA-861.3 content light level.
typedef struct FlowHDRMetadata_r1 {
    uint32_t size;
    /// cd/m²; 0 if unknown.
    int32_t max_cll;
    int32_t max_fall;
    /// Red, green, and blue primaries, then the white point, as CIE 1931 x, y; all 0 if not signaled.
    double display_primaries[8];
    /// cd/m²; both 0 if not signaled.
    double display_luminance_min;
    double display_luminance_max;
} FlowHDRMetadata;

/// A compressed video stream's parameters.
typedef struct FlowVideoFormat_r1 {
    uint32_t size;
    /// Container's FourCC for the codec (FFmpeg's codec_tag); 0 if none.
    uint32_t codec_tag;
    /// FFmpeg codec name, e.g. `hevc`.
    FlowStr codec;
    /// As the bitstream signals it (H.264 profile_idc, HEVC general_profile_idc, VP9 profile); -1 if unknown.
    int32_t profile;
    int32_t level;
    /// Luma bit depth.
    int32_t bit_depth;
    /// 0 if unknown or monochrome.
    int32_t chroma_bit_depth;
    /// Picture size after cropping, in stored orientation.
    int32_t width;
    int32_t height;
    /// Clockwise degrees (0, 90, 180, 270), applied after `mirrored`.
    int32_t rotation;
    /// Displayed width of one stored pixel ÷ its height; 1:1 for square pixels.
    int32_t pixel_aspect_numerator;
    int32_t pixel_aspect_denominator;
    /// Nominal frames per second; 0/0 if unknown or variable.
    int32_t frame_rate_numerator;
    int32_t frame_rate_denominator;
    /// H.264 max_num_reorder_frames, HEVC sps_max_num_reorder_pics; -1 if unknown.
    int32_t reorder_depth;
    /// FLOW_CHROMA_*; for FLOW_CHROMA_SUBSAMPLED, log2 of luma samples per chroma sample (4:2:0 is 1, 1).
    uint8_t chroma_format;
    uint8_t chroma_log2_horizontal;
    uint8_t chroma_log2_vertical;
    /// H.273 ColourPrimaries, TransferCharacteristics, and MatrixCoefficients; 2 if unspecified.
    uint8_t color_primaries;
    uint8_t color_transfer;
    uint8_t color_matrix;
    /// FLOW_COLOR_RANGE_*.
    uint8_t color_range;
    /// H.273 Chroma420SampleLocType, or FLOW_CHROMA_LOCATION_UNSPECIFIED.
    uint8_t chroma_location;
    /// Horizontal flip of the stored picture: 0 or 1.
    uint8_t mirrored;
    /// Static HDR metadata; NULL if none.
    const FlowHDRMetadata *hdr;
    /// Codec configuration record: avcC, hvcC, av1C; for VP9 the vpcC box payload.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowVideoFormat;

/// A compressed audio stream's parameters.
typedef struct FlowAudioFormat_r1 {
    uint32_t size;
    uint32_t codec_tag;
    FlowStr codec;
    int32_t sample_rate;
    int32_t channel_count;
    /// Speaker positions, bit n FFmpeg's AVChannel n (bits 0–17 are WAVEFORMATEXTENSIBLE's dwChannelMask), channels in
    /// bit order; 0 if unknown or not in bit order.
    uint64_t channel_mask;
    /// Bytes per coded block (FFmpeg's block_align); 0 if none.
    int32_t block_align;
    /// AudioSpecificConfig, magic cookie.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowAudioFormat;

/// A subtitle stream's parameters.
typedef struct FlowSubtitleFormat_r1 {
    uint32_t size;
    uint32_t codec_tag;
    FlowStr codec;
    /// Canvas of bitmap subtitles or the text box of timed text; 0 × 0 if none.
    int32_t width;
    int32_t height;
    /// tx3g sample description, ASS header, VobSub palette.
    const uint8_t *extradata;
    uint64_t extradata_size;
} FlowSubtitleFormat;

#define FLOW_TRACK_OTHER 0
#define FLOW_TRACK_VIDEO 1
#define FLOW_TRACK_AUDIO 2
#define FLOW_TRACK_SUBTITLE 3

/// One stream of a container.
typedef struct FlowTrack_r1 {
    uint32_t size;
    /// Matches FlowPacket.track_index.
    int32_t index;
    /// FLOW_TRACK_*; the format of that kind is set, the others are NULL.
    int32_t kind;
    uint8_t is_default;
    const FlowVideoFormat *video;
    const FlowAudioFormat *audio;
    const FlowSubtitleFormat *subtitle;
    FlowTime duration;
    /// BCP 47 or ISO 639 code from the container.
    FlowStr language;
    FlowStr title;
} FlowTrack;

/// A file embedded in the container, e.g. a font for subtitles.
typedef struct FlowAttachment_r1 {
    uint32_t size;
    FlowStr name;
    FlowStr mime_type;
    const uint8_t *data;
    uint64_t data_size;
} FlowAttachment;

// MARK: Data plane

/// A compressed access unit.
typedef struct FlowPacket_r1 {
    uint32_t size;
    int32_t track_index;
    FlowTime pts;
    FlowTime dts;
    FlowTime duration;
    const uint8_t *bytes;
    uint64_t byte_count;
    /// Keeps `bytes` alive. A decoder retains it to use `bytes` after `decode` returns, and may release it on any thread.
    FlowRef *owner;
    /// Audio sample frames to drop from the start and end of the decoded output (encoder delay, padding).
    int32_t trim_start;
    int32_t trim_end;
    /// Zeroed bytes readable after `bytes`.
    int32_t padding;
    /// Seek generation, set by Flow; decoders copy it to their frames.
    uint32_t generation;
    uint8_t is_keyframe;
    /// Decode for reference only and drop the output.
    uint8_t is_discardable;
} FlowPacket;

/// A decoded picture.
typedef struct FlowVideoFrame_r1 {
    uint32_t size;
    uint32_t generation;
    /// IOSurface-backed, in the decoder's output layout. Borrowed: Flow retains it.
    CVPixelBufferRef pixel_buffer;
    FlowTime pts;
    FlowTime duration;
    /// As in FlowVideoFormat.
    int32_t rotation;
    int32_t pixel_aspect_numerator;
    int32_t pixel_aspect_denominator;
    uint8_t color_primaries;
    uint8_t color_transfer;
    uint8_t color_matrix;
    uint8_t color_range;
    uint8_t chroma_location;
    uint8_t mirrored;
} FlowVideoFrame;

// MARK: Media sources

/// Random-access bytes of a URL, e.g. a file on a server, that a demuxer reads.
typedef struct FlowMediaSource_r1 {
    uint32_t size;
    void *ctx;
    /// Stable; valid until `destroy`.
    FlowStr (*url)(void *ctx);
    uint8_t (*is_seekable)(void *ctx);
    /// Total size; -1 if unknown (live).
    int64_t (*length)(void *ctx);
    /// Demux thread, may block on I/O: reads up to `count` bytes at `offset`. Returns the count, 0 at end of file, or a
    /// FLOW_ERROR_*.
    int64_t (*read)(void *ctx, void *buffer, uint64_t count, int64_t offset, FlowError *error);
    /// Any thread: makes a blocked `read` return soon and every later one fail. Cannot be undone. NULL if reads never
    /// block for long.
    void (*cancel)(void *ctx);
    /// NULL in sources Flow passes to a demuxer.
    void (*destroy)(void *ctx);
} FlowMediaSource;

/// Opens URLs of the schemes in its FlowComponentInfo into FlowMediaSources; registered with
/// FlowComponentRegistry.register_media_source (FLOW_CAP_MEDIA_SOURCE).
typedef struct FlowMediaSourceFactory_r1 {
    uint32_t size;
    void *ctx;
    /// Control plane, may block on I/O: opens `url` into `source`. Fail to let the next factory try.
    int32_t (*open)(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error);
    void (*destroy)(void *ctx);
} FlowMediaSourceFactory;

/// From Flow: opens further URLs for a demuxer (playlists, segments).
typedef struct FlowMediaOpener_r1 {
    uint32_t size;
    void *ctx;
    /// Control plane, may block on I/O: opens `url` through the registered media sources into `source`, which the
    /// caller destroys.
    int32_t (*open)(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error);
} FlowMediaOpener;

// MARK: Demuxers

#define FLOW_PROBE_UNSUPPORTED 0
/// Matched by file extension only.
#define FLOW_PROBE_FILE_EXTENSION 50
/// Matched by content signature.
#define FLOW_PROBE_CERTAIN 100

#define FLOW_SEEK_KEYFRAME 0
#define FLOW_SEEK_EXACT 1

/// Reads packets of a container's tracks from a FlowMediaSource. Every function but `cancel` and `destroy` runs on
/// the Demux thread.
typedef struct FlowDemuxer_r1 {
    uint32_t size;
    void *ctx;
    /// Stable; what a track points to stays valid until `destroy`.
    uint32_t (*track_count)(void *ctx);
    void (*track)(void *ctx, uint32_t index, FlowTrack *track);
    /// Embedded files; stable, valid until `destroy`. NULL if none.
    uint32_t (*attachment_count)(void *ctx);
    void (*attachment)(void *ctx, uint32_t index, FlowAttachment *attachment);
    /// Before the first `read_packet`, and again when the subtitle track changes; packets of other tracks need not be
    /// read. A track enabled later delivers packets from the next `seek` on.
    void (*set_enabled_tracks)(void *ctx, const int32_t *indices, uint32_t count);
    /// The next packet in file order: FLOW_OK, FLOW_END_OF_STREAM, or an error, which ends the playback. The packet's
    /// `owner` reference passes to Flow.
    int32_t (*read_packet)(void *ctx, FlowPacket *packet, FlowError *error);
    /// Repositions so the next packets start at the keyframe at or before `time` for every enabled track; enabled
    /// subtitle tracks also send again the packets still showing there. `mode` is FLOW_SEEK_*; Flow trims to `time`
    /// itself for FLOW_SEEK_EXACT.
    int32_t (*seek)(void *ctx, FlowTime time, int32_t mode, FlowError *error);
    /// Any thread, also during `read_packet` or `seek`: makes them return soon and every later call fail. Flow then
    /// cancels the demuxer's source; the demuxer cancels sources it opened itself. NULL if it blocks only in its source.
    void (*cancel)(void *ctx);
    void (*destroy)(void *ctx);
} FlowDemuxer;

/// Makes FlowDemuxers for the containers it recognizes; registered with FlowComponentRegistry.register_demuxer
/// (FLOW_CAP_MEDIA_DEMUXER).
typedef struct FlowDemuxerFactory_r1 {
    uint32_t size;
    void *ctx;
    /// Control plane: FLOW_PROBE_* or between; higher wins.
    int32_t (*probe)(void *ctx, const FlowMediaSource *source);
    /// Control plane: `source` and `opener` stay valid until the demuxer is destroyed.
    int32_t (*make)(void *ctx, const FlowMediaSource *source, const FlowMediaOpener *opener, FlowDemuxer *demuxer,
                    FlowError *error);
    void (*destroy)(void *ctx);
} FlowDemuxerFactory;

// MARK: Decoders

/// What a decoder factory's `support` returns; FLOW_SUPPORT_HARDWARE is preferred over FLOW_SUPPORT_SOFTWARE.
#define FLOW_SUPPORT_NONE 0
#define FLOW_SUPPORT_SOFTWARE 1
#define FLOW_SUPPORT_HARDWARE 2

/// Decoded Y'CbCr layouts in IOSurface-backed CVPixelBuffers, named by the CoreVideo pixel format
/// type of the video range. A full-range frame's buffer has CoreVideo's full-range type where one exists (`420f`,
/// `xf20`, `f420`); its range is FlowVideoFrame.color_range. Samples wider than 8 bits are 16-bit little-endian.
/// 8-bit 4:2:0, Y' plane and interleaved CbCr plane (`420v`).
#define FLOW_PIXEL_FORMAT_NV12 0x34323076u
/// 10-bit 4:2:0, bi-planar, in the high bits (`x420`).
#define FLOW_PIXEL_FORMAT_P010 0x78343230u
/// 8-bit 4:2:2, bi-planar (`422v`).
#define FLOW_PIXEL_FORMAT_NV16 0x34323276u
/// 10-bit 4:2:2, bi-planar, in the high bits (`x422`).
#define FLOW_PIXEL_FORMAT_P210 0x78343232u
/// 8-bit 4:4:4, bi-planar (`444v`).
#define FLOW_PIXEL_FORMAT_NV24 0x34343476u
/// 10-bit 4:4:4, bi-planar, in the high bits (`x444`).
#define FLOW_PIXEL_FORMAT_P410 0x78343434u
/// 8-bit luma only; chroma is neutral (`L008`).
#define FLOW_PIXEL_FORMAT_GRAY 0x4C303038u
/// 10-bit luma only, in the high bits (`L010`).
#define FLOW_PIXEL_FORMAT_GRAY10 0x4C303130u
/// 8-bit 4:2:0, Y', Cb, and Cr planes, FFmpeg's yuv420p (`y420`).
#define FLOW_PIXEL_FORMAT_YUV420P 0x79343230u
/// 8-bit 4:2:2, three planes, FFmpeg's yuv422p (Flow's `Fy22`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV422P 0x46793232u
/// 8-bit 4:4:4, three planes, FFmpeg's yuv444p (Flow's `Fy44`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV444P 0x46793434u
/// 10-bit 4:2:0, three planes, in the low bits, FFmpeg's yuv420p10le (Flow's `Fx20`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV420P10 0x46783230u
/// 10-bit 4:2:2, three planes, in the low bits, FFmpeg's yuv422p10le (Flow's `Fx22`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV422P10 0x46783232u
/// 10-bit 4:4:4, three planes, in the low bits, FFmpeg's yuv444p10le (Flow's `Fx44`, both ranges).
#define FLOW_PIXEL_FORMAT_YUV444P10 0x46783434u

/// The most FlowVideoDecoder.output_delay may be.
#define FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY 24

/// From Flow: where a video decoder pushes its frames; never blocks. Valid until the decoder is destroyed.
typedef struct FlowFrameSink_r1 {
    uint32_t size;
    void *ctx;
    /// Video decode thread or the decoder's callback, one at a time, in increasing PTS order.
    void (*push)(void *ctx, const FlowVideoFrame *frame);
    /// Decoder's callback, after `frames_in_flight` dropped without a `push` in the same callback, so Flow can resume
    /// decoding. Extra calls are harmless.
    void (*frames_in_flight_did_decrease)(void *ctx);
} FlowFrameSink;

/// Decodes packets into frames. Every function but `destroy` runs on the Video decode thread. Frames are
/// IOSurface-backed in `output_format`, with their color filled in and not converted, in increasing PTS order, with the
/// packet's generation; a discardable packet yields no frame.
typedef struct FlowVideoDecoder_r1 {
    uint32_t size;
    void *ctx;
    /// Stable: the FLOW_PIXEL_FORMAT_* of every frame, one of FlowVideoDecoderConfiguration.accepting.
    uint32_t (*output_format)(void *ctx);
    /// Stable: 0 if the decoder converts its native layout to `output_format`.
    uint8_t (*output_is_native)(void *ctx);
    /// Packets accepted without a frame, drop, or error back yet; 0 after `drain` and `flush`. Cheap (an atomic load).
    /// NULL for decoders that push every frame before `decode` returns.
    int32_t (*frames_in_flight)(void *ctx);
    /// Stable: most frames kept after a call returns besides those in flight; at most
    /// FLOW_VIDEO_DECODER_MAX_OUTPUT_DELAY.
    int32_t (*output_delay)(void *ctx);
    /// May return before the frame is out. Fail only when decoding cannot go on (skip corrupt packets).
    int32_t (*decode)(void *ctx, const FlowPacket *packet, FlowError *error);
    /// At end of stream: pushes every pending frame before returning.
    int32_t (*drain)(void *ctx, FlowError *error);
    /// Drops pending frames and state, keeps resources; no frame may be pushed after it returns.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowVideoDecoder;

/// What FlowVideoDecoderFactory.make takes.
typedef struct FlowVideoDecoderConfiguration_r1 {
    uint32_t size;
    const FlowVideoFormat *format;
    /// FLOW_PIXEL_FORMAT_* the display samples; the decoder outputs its preferred one of them.
    const uint32_t *accepting;
    uint32_t accepting_count;
    /// Most pushed frames Flow holds at once; a decoder with a bounded pool needs them plus its own references.
    int32_t held_frames;
    /// 1 for frames nobody waits on in real time (thumbnails): decode at a lower priority where possible.
    uint8_t background;
} FlowVideoDecoderConfiguration;

/// Makes FlowVideoDecoders for the formats it supports; registered with FlowComponentRegistry.register_video_decoder
/// (FLOW_CAP_VIDEO_DECODER).
typedef struct FlowVideoDecoderFactory_r1 {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*. For FLOW_SUPPORT_NONE, also when none of the layouts it can output is in `accepting`, a reason
    /// in `reason`, e.g. "12-bit is not supported".
    int32_t (*support)(void *ctx, const FlowVideoFormat *format, const uint32_t *accepting, uint32_t accepting_count,
                       FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowVideoDecoderConfiguration *configuration, const FlowFrameSink *sink,
                    FlowVideoDecoder *decoder, FlowError *error);
    void (*destroy)(void *ctx);
} FlowVideoDecoderFactory;

/// Interleaved native-endian Float32 samples.
typedef struct FlowPCMFormat_r1 {
    uint32_t size;
    int32_t sample_rate;
    int32_t channel_count;
    /// For passthrough, the FFmpeg codec name of the IEC 61937 bursts the samples carry; empty for decoded audio.
    FlowStr passthrough;
} FlowPCMFormat;

/// From Flow: where an audio decoder writes its PCM. Valid until the decoder is destroyed.
typedef struct FlowPCMSink_r1 {
    uint32_t size;
    void *ctx;
    /// Audio decode thread, only inside `decode` or `drain`: `sample_count` floats (frames × `channel_count`),
    /// interleaved in the output format; `pts` is the first frame's media time, or none to continue right after the
    /// previous write.
    void (*write)(void *ctx, const float *samples, uint64_t sample_count, FlowTime pts);
} FlowPCMSink;

/// Decodes packets into PCM. Every function but `destroy` runs on the Audio decode thread. Applies the packet's trim
/// and discardable flag to the output.
typedef struct FlowAudioDecoder_r1 {
    uint32_t size;
    void *ctx;
    /// Writes the PCM to the sink before returning. Fail only when decoding cannot go on.
    int32_t (*decode)(void *ctx, const FlowPacket *packet, FlowError *error);
    /// At end of stream: writes buffered samples (decoder delay, resampler tail).
    int32_t (*drain)(void *ctx, FlowError *error);
    /// Drops buffered samples and state; keeps resources.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowAudioDecoder;

/// What FlowAudioDecoderFactory.make takes.
typedef struct FlowAudioDecoderConfiguration_r1 {
    uint32_t size;
    const FlowAudioFormat *format;
    /// Decoded audio is resampled to it; with `passthrough` set, the packets are written as IEC 61937 bursts in it.
    const FlowPCMFormat *output;
} FlowAudioDecoderConfiguration;

/// Makes FlowAudioDecoders for the formats it supports; registered with FlowComponentRegistry.register_audio_decoder
/// (FLOW_CAP_AUDIO_DECODER).
typedef struct FlowAudioDecoderFactory_r1 {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*, with a reason for FLOW_SUPPORT_NONE.
    int32_t (*support)(void *ctx, const FlowAudioFormat *format, FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowAudioDecoderConfiguration *configuration, const FlowPCMSink *sink,
                    FlowAudioDecoder *decoder, FlowError *error);
    /// Control plane: 1 with the format of `format`'s IEC 61937 bursts in `output` if `make` packs them for
    /// passthrough, else 0. `output->passthrough` stays valid until `destroy`. NULL if never.
    uint8_t (*passthrough_format)(void *ctx, const FlowAudioFormat *format, FlowPCMFormat *output);
    void (*destroy)(void *ctx);
} FlowAudioDecoderFactory;

/// What FlowSubtitleDecoder.kind returns: text events in ASS, or bitmaps.
#define FLOW_SUBTITLE_ASS 0
#define FLOW_SUBTITLE_BITMAP 1

/// A text subtitle event.
typedef struct FlowASSEvent_r1 {
    uint32_t size;
    FlowTime pts;
    /// None: until the next event.
    FlowTime duration;
    /// Matroska event line `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`.
    FlowStr line;
} FlowASSEvent;

/// A bitmap of a subtitle event: premultiplied BGRA rows of `stride` bytes.
typedef struct FlowBitmapRect_r1 {
    uint32_t size;
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
    int32_t stride;
    const uint8_t *pixels;
} FlowBitmapRect;

/// A bitmap subtitle event.
typedef struct FlowBitmapEvent_r1 {
    uint32_t size;
    FlowTime pts;
    /// None: until the next event (always for PGS).
    FlowTime duration;
    /// Coordinate space of the rects.
    int32_t canvas_width;
    int32_t canvas_height;
    /// None clears the screen.
    const FlowBitmapRect *const *rects;
    uint32_t rect_count;
} FlowBitmapEvent;

/// From Flow: where FlowSubtitleDecoder.decode adds events; Flow copies them.
typedef struct FlowSubtitleEventSink_r1 {
    uint32_t size;
    void *ctx;
    void (*add_ass)(void *ctx, const FlowASSEvent *event);
    void (*add_bitmap)(void *ctx, const FlowBitmapEvent *event);
} FlowSubtitleEventSink;

/// Decodes packets into subtitle events. Every function but `destroy` runs on the Subtitle thread.
typedef struct FlowSubtitleDecoder_r1 {
    uint32_t size;
    void *ctx;
    /// Stable: FLOW_SUBTITLE_*, which picks the renderer.
    int32_t (*kind)(void *ctx);
    /// Styles and script info of a text track, valid until `destroy`; empty for bitmap subtitles.
    FlowStr (*ass_header)(void *ctx);
    /// Adds the packet's events, possibly none. Fail only when decoding cannot go on; Flow then turns the track off.
    int32_t (*decode)(void *ctx, const FlowPacket *packet, const FlowSubtitleEventSink *events, FlowError *error);
    /// Drops pending state (seek); keeps resources.
    void (*flush)(void *ctx);
    void (*destroy)(void *ctx);
} FlowSubtitleDecoder;

/// Makes FlowSubtitleDecoders for the formats it supports; registered with
/// FlowComponentRegistry.register_subtitle_decoder (FLOW_CAP_SUBTITLE_DECODER).
typedef struct FlowSubtitleDecoderFactory_r1 {
    uint32_t size;
    void *ctx;
    /// FLOW_SUPPORT_*, with a reason for FLOW_SUPPORT_NONE.
    int32_t (*support)(void *ctx, const FlowSubtitleFormat *format, FlowError *reason);
    /// Control plane. Fail to fall back to the next factory.
    int32_t (*make)(void *ctx, const FlowSubtitleFormat *format, FlowSubtitleDecoder *decoder, FlowError *error);
    void (*destroy)(void *ctx);
} FlowSubtitleDecoderFactory;

// MARK: Display Graph nodes

/// FlowDisplayNode.runtime of Flow's Metal 4 Display Graph runtime.
#define FLOW_RUNTIME_METAL4 "metal4"

/// Formats of a node's textures: FlowNodeSpec.pixel_format and FlowScratchTexture.format. Metal reads a channel the
/// format lacks as 0, and a missing alpha as 1.
#define FLOW_TEXTURE_FORMAT_R16F 0
#define FLOW_TEXTURE_FORMAT_RG16F 1
#define FLOW_TEXTURE_FORMAT_RGBA16F 2
#define FLOW_TEXTURE_FORMAT_R32F 3
#define FLOW_TEXTURE_FORMAT_RG32F 4
#define FLOW_TEXTURE_FORMAT_RGBA32F 5

/// A node's input or output.
typedef struct FlowNodeSpec_r1 {
    uint32_t size;
    int32_t width;
    int32_t height;
    /// FLOW_TEXTURE_FORMAT_*. A decoded plane has one channel for luma and two for chroma. An output holds every channel
    /// of the picture at the hook (R16F is enough for luma, RG16F for chroma), or Flow leaves the node out; with
    /// "savedTexture" it may have any format.
    int32_t pixel_format;
    /// Where the texture's samples sit, normalized to the picture (mpv NAME_off in texels).
    double offset_x;
    double offset_y;
} FlowNodeSpec;

/// A texture Flow makes for the node's pass alone, e.g. between its dispatches.
typedef struct FlowScratchTexture_r1 {
    uint32_t size;
    int32_t width;
    int32_t height;
    /// FLOW_TEXTURE_FORMAT_*.
    int32_t format;
} FlowScratchTexture;

/// What the node's pass writes, and what it reads in this plan, which `configure` fills. Flow zeroes it and each struct
/// it points to, and sets their `size`.
typedef struct FlowNodeTextures_r2 {
    uint32_t size;
    FlowNodeSpec *output;
    /// Room for `scratch_capacity` (32 or more) scratch textures; configure fills the first `scratch_count`.
    FlowScratchTexture *const *scratch;
    uint32_t scratch_capacity;
    uint32_t scratch_count;
    /// FLOW_CAP_DISPLAY_NODE_STATE (NodeTextures.state): what `encode` reads in this plan, e.g. values from `context`,
    /// which FlowMetal4NodePass.state of the plan's passes points to; NULL for none. Flow takes it only when `configure`
    /// returns FLOW_OK.
    void *state;
    /// Main thread, once, with the node's ctx: frees `state` after the GPU finished every frame of the pipelines that
    /// used it, and before the node's `destroy`. NULL if `state` needs no freeing.
    void (*state_release)(void *ctx, void *state);
} FlowNodeTextures;

/// A Display Graph node (docs/architecture/rendering.md#runtime-interface); registered with
/// FlowComponentRegistry.register_display_node (FLOW_CAP_DISPLAY_NODE). Flow copies it, and its runtime
/// interface, at registration. `destroy` runs once, on the main thread, after the module was deactivated, every
/// pipeline that ran the node was released, the GPU finished every frame that ran it, and every other call returned:
/// the node may then free its pipeline states, textures, and residency set.
///
/// `descriptor` and `context` are JSON objects (NodeDescriptor, NodeContext), sizes `{width, height}`:
///   {"hook": "main", "isPointwise": true, "isSampler": false, "readsInput": true, "colorSpace": "nonlinearRGB",
///    "qualityLevels": 1, "properties": ["com.example.strength"], "bindings": ["MAIN"], "savedTexture": "FOO"}
///   {"hook": "scaled", "nativeSize": {"width": 1920, "height": 1080}, "scaledSize": {"width": 3840, "height": 2160},
///    "properties": {"com.example.strength": 40}, "sourcePeak": null, "targetPeak": null, "arguments": {"passes": 2},
///    "bindings": {"MAIN": {"width": 1920, "height": 1080, "pixelFormat": 2, "offset": {"x": 0, "y": 0}}}}
/// `nativeSize` is NATIVE's, without binding it, which would merge the planes into a texture each frame: that of the
/// picture the Display Graph gets, which a Frame Graph node may have resized, unless a node before this one at
/// plane(luma) or native resized it. At a plane hook it is luma's size so far. The size before those nodes is each
/// frame's FlowFrameInfo.size.
/// `arguments` are those of the FlowNodeType entry that made the node, {} for a registered node. In the descriptor,
/// only `hook` is required; the others default to false, false, true, the hook's color space, 1, [], [], and none.
/// A sampler ("isSampler") is the fetch of a pass of Flow's (docs/architecture/rendering.md#hook-points): at `scale`,
/// the scaler; it has no scratch textures, bindings, or saved texture. Hooks:
/// plane(luma), plane(chroma), plane(alpha), plane(rgb), plane(xyz), plane-scaled(chroma), plane-scaled(alpha), native,
/// main, linear, sigmoid, pre-kernel, scale, post-kernel, scaled, tonemap, output, overlay, dither. Color spaces: yCbCr,
/// nonlinearRGB, linearRGB. Property values are encoded as MCP shows them (docs/mcp.md#playback-state).
typedef struct FlowDisplayNode_r1 {
    uint32_t size;
    void *ctx;
    /// The runtime that runs it, e.g. FLOW_RUNTIME_METAL4.
    FlowStr runtime;
    /// Read once at registration; its id is FlowComponentInfo.id.
    FlowStr descriptor;
    /// Main thread, each time the graph compiles, possibly while the Render thread encodes the node for an earlier
    /// plan: the output for `input` and `context` (at `scale`, only `scaledSize`; after it, only the input's size,
    /// without an offset), any scratch textures, and with FLOW_CAP_DISPLAY_NODE_STATE what `encode` reads in this plan,
    /// into `textures`; keep the plan's values there, not in the node the plans share. Fail to leave the node out of
    /// this plan; check here what needs no device, e.g. that the shader library exists. The runtime's `prepare` must
    /// not depend on it: `flow-module test` also prepares a node left out.
    int32_t (*configure)(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures, FlowError *error);
    /// Picks a quality level below "qualityLevels" (0 is the best) between two frames, when Flow is short of GPU time;
    /// must not block or allocate. NULL with one quality level.
    void (*set_quality)(void *ctx, int32_t level);
    /// The runtime's interface, called with `ctx`: for FLOW_RUNTIME_METAL4 a FlowMetal4Node, or with "isSampler" a
    /// FlowMetal4Sampler. Read during the call.
    const void *runtime_interface;
    void (*destroy)(void *ctx);
} FlowDisplayNode;

/// A texture the node binds.
typedef struct FlowMetal4NodeTexture_r1 {
    uint32_t size;
    FlowMTLTexture texture;
    /// As in FlowNodeSpec.
    double offset_x;
    double offset_y;
    /// Scales its samples to normalized code values (mpv NAME_mul).
    float multiplier;
} FlowMetal4NodeTexture;

/// One frame of the node's pass.
typedef struct FlowMetal4NodePass_r2 {
    uint32_t size;
    /// The picture at its hook. Without "readsInput", its memory may hold another texture: do not bind it.
    FlowMTLTexture input;
    double input_offset_x;
    double input_offset_y;
    float input_multiplier;
    /// The descriptor's "bindings", in order; pointers, so the element struct can grow.
    const FlowMetal4NodeTexture *const *bindings;
    uint32_t binding_count;
    /// Its FlowNodeSpec size; the drawable when the node runs last.
    FlowMTLTexture output;
    /// `uniform_length` bytes of shared memory the GPU reads only for this frame; bind them at `uniform_address`.
    void *uniforms;
    uint64_t uniform_address;
    uint32_t uniform_length;
    /// The display's current EDR headroom (peak over SDR white): a `tonemap` node without "targetPeak" maps to it times
    /// SDR white.
    double headroom;
    /// This frame's FlowFrameInfo (Shaders/Include/Flow/ShaderABI.h), `frame_info_length` bytes. Its fields are only
    /// appended and FLOW_TRANSFER_* never change: copy min(length, sizeof) and zero the rest.
    const void *frame_info;
    uint32_t frame_info_length;
    /// The scratch textures configure asked for, in order: private, shader read and write. Their memory holds other
    /// textures outside the pass, so their contents are undefined when it starts.
    const FlowMTLTexture *scratch;
    uint32_t scratch_count;
    /// FLOW_CAP_DISPLAY_NODE_STATE: FlowNodeTextures.state of the plan this pass is of.
    void *state;
} FlowMetal4NodePass;

/// What FlowDisplayNode.runtime_interface points to for FLOW_RUNTIME_METAL4 (FLOW_CAP_DISPLAY_NODE_METAL4), called
/// with the FlowDisplayNode's ctx.
typedef struct FlowMetal4Node_r1 {
    uint32_t size;
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: compile
    /// and cache pipeline states for `device`, thread-safely. A failure leaves the node out of later plans.
    int32_t (*prepare)(void *ctx, FlowMTLDevice device, FlowError *error);
    /// Render thread, once per frame; must not block or allocate. The node makes its own argument table, sets its own
    /// pipeline state and table on `encoder`, dispatches, reads `pass->input` (only with "readsInput") and writes all of
    /// `pass->output`. Flow orders the pass only after passes that write what it reads, or read or write what it writes,
    /// among the plan's textures and its scratch textures; other passes may run meanwhile, so a resource of its own that
    /// several of its passes write needs a dispatch barrier of its own, as does a dispatch that reads what an earlier one
    /// of the pass wrote. Flow rebinds its own pipeline state and table after. `configure` may run meanwhile on
    /// the main thread, for another plan: read this plan's values from `pass->state`.
    void (*encode)(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass);
    /// Main thread after a successful `prepare`: resources of its own the GPU uses, made resident for each frame that
    /// runs the node; valid until `destroy`. NULL if none.
    FlowMTLResidencySet (*residency_set)(void *ctx);
} FlowMetal4Node;

/// What FlowMetal4Sampler.prepare fills: a function with the signature of `flow_sample` in the Shader ABI's
/// FlowShader.h, which Flow links into its pass under that name. Each is valid until the node's `destroy`.
typedef struct FlowMetal4SamplerFunction_r1 {
    uint32_t size;
    /// Made on `prepare`'s device, e.g. from the module's metallib.
    FlowMTLLibrary library;
    /// The `[[visible]]` function of `library`, of any name.
    FlowStr name;
    /// Specializes the function; NULL for none.
    FlowMTLFunctionConstantValues constants;
} FlowMetal4SamplerFunction;

/// What FlowDisplayNode.runtime_interface points to for FLOW_RUNTIME_METAL4 with "isSampler"
/// (FLOW_CAP_DISPLAY_SAMPLER_METAL4), called with the FlowDisplayNode's ctx.
typedef struct FlowMetal4Sampler_r1 {
    uint32_t size;
    /// Any thread but Render, possibly concurrently, before a pipeline runs the node and again for each new one: the
    /// function, into `function`. The same function each time: Flow keys its pipelines by the module, the node's id,
    /// and its entry's arguments. A failure leaves the node out of later plans.
    int32_t (*prepare)(void *ctx, FlowMTLDevice device, FlowMetal4SamplerFunction *function, FlowError *error);
    /// Render thread, once per frame; must not block or allocate. Writes the function's `uniforms`, `uniform_length`
    /// bytes the GPU reads only for this frame; `headroom` as FlowMetal4NodePass.headroom, and with
    /// FLOW_CAP_DISPLAY_NODE_STATE `state` as FlowMetal4NodePass.state (else NULL). NULL if the function reads no
    /// uniforms.
    void (*encode)(void *ctx, void *uniforms, uint32_t uniform_length, double headroom, void *state);
    /// As FlowMetal4Node.residency_set: resources of its own the function reads.
    FlowMTLResidencySet (*residency_set)(void *ctx);
} FlowMetal4Sampler;

// MARK: Frame Graph nodes

/// The frames of a stream, which a Frame Graph node reads or writes.
typedef struct FlowStreamSpec_r1 {
    uint32_t size;
    /// In stored orientation.
    int32_t width;
    int32_t height;
    /// FLOW_PIXEL_FORMAT_*.
    uint32_t pixel_format;
    /// Nominal frames per second; 0/0 if unknown or variable.
    int32_t frame_rate_numerator;
    int32_t frame_rate_denominator;
    /// As in FlowVideoFormat.
    uint8_t color_primaries;
    uint8_t color_transfer;
    uint8_t color_matrix;
    uint8_t color_range;
    uint8_t chroma_location;
} FlowStreamSpec;

/// A Frame Graph node (docs/architecture/rendering.md#frame-graph), which a node type of FLOW_NODE_GRAPH_FRAME adds
/// with FlowNodeSink.add_frame_node (FLOW_CAP_FRAME_NODE): one output frame per input frame, of the same time, unless its
/// runtime lets it raise the frame rate. Flow copies it, and its runtime interface. `destroy` runs once, on the main thread, after the segment that ran it was
/// released and the GPU finished every frame it encoded.
typedef struct FlowFrameNode_r1 {
    uint32_t size;
    void *ctx;
    /// The runtime that runs it, e.g. FLOW_RUNTIME_METAL4.
    FlowStr runtime;
    /// The runtime's interface, called with `ctx`: for FLOW_RUNTIME_METAL4 a FlowMetal4FilterNode. Read during the call.
    const void *runtime_interface;
    void (*destroy)(void *ctx);
} FlowFrameNode;

/// The most FlowMetal4FilterNode.frames_before and frames_after may be, each.
#define FLOW_FRAME_WINDOW_MAX 4

/// A frame of FlowMetal4FramePass.window.
typedef struct FlowMetal4WindowFrame_r1 {
    uint32_t size;
    uint32_t plane_count;
    /// As FlowMetal4FramePass.input.
    const FlowMTLTexture *planes;
    /// Same index, same frame. Consecutive frames have consecutive ones; a number is skipped at a seek or a gap, and none
    /// returns within a segment. What a node keeps between calls is a cache by it. Textures are reused between frames, so
    /// never identify a frame by its texture.
    uint64_t index;
} FlowMetal4WindowFrame;

/// One output frame of a FlowMetal4FilterNode: the plane textures of its input and output, plane `i` of the layout's in
/// order, of MTLPixelFormat R8Unorm, RG8Unorm, R16Unorm, or RG16Unorm by its components and bytes per sample (samples as
/// the layout stores them, e.g. P010's in the high bits).
typedef struct FlowMetal4FramePass_r2 {
    uint32_t size;
    /// The segment's input frame, or the node before's output, of the spec `prepare` got: the last one at or before the
    /// output's time.
    const FlowMTLTexture *input;
    uint32_t input_count;
    /// Of the spec `prepare` returned.
    const FlowMTLTexture *output;
    uint32_t output_count;
    /// FLOW_CAP_FRAME_NODE_WINDOW: frames_before + 1 + frames_after frames in time order; pointers, so the element struct
    /// can grow. `window[frames_before]` is `input`. Past the stream's start or end, a seek, or a gap: the nearest frame
    /// on this side, with that frame's index.
    const FlowMetal4WindowFrame *const *window;
    uint32_t window_count;
    /// FLOW_CAP_FRAME_NODE_WINDOW: where the output lies from `input` (0) to the next frame (1), below 1; 0 without a frame
    /// rate change or a next frame.
    double position;
} FlowMetal4FramePass;

/// What FlowFrameNode.runtime_interface points to for FLOW_RUNTIME_METAL4 (FLOW_CAP_FRAME_NODE_METAL4), called with the
/// FlowFrameNode's ctx. Consecutive nodes of FLOW_RUNTIME_METAL4, Flow's own too, run in one segment, which reads the
/// frames in place, writes the last node's output into IOSurfaces of its pool, and commits and waits for the GPU itself.
typedef struct FlowMetal4FilterNode_r2 {
    uint32_t size;
    /// FLOW_PIXEL_FORMAT_* it reads, preferred first; the segment's first node's are what the decoder may output.
    /// Read once, when the node is added.
    const uint32_t *pixel_formats;
    uint32_t pixel_format_count;
    /// Any thread but the main one, possibly concurrently; may block; once, as a node belongs to one segment.
    /// Compiles its pipeline states on `device` and writes the spec of its output for `input`, whose layout is in
    /// `pixel_formats`, into `output`: it starts as `input`, so change only what differs. Any size, layout, and color. The
    /// frame rate must stay, but with FLOW_CAP_FRAME_NODE_WINDOW and `frames_after` above 0 it may be higher than a known
    /// one of `input`: Flow then outputs at that rate. Fail to leave the segment out.
    int32_t (*prepare)(void *ctx, const FlowStreamSpec *input, FlowMTLDevice device, FlowStreamSpec *output,
                       FlowError *error);
    /// Frame Graph task, at most once per output frame, in their order; must not block. Sets its own pipeline states and
    /// argument tables on `encoder` and dispatches, reading `pass->input` or `pass->window` and writing every plane of
    /// `pass->output`, which depends only on `pass`. Flow orders it after the node before; its own dispatches that depend on
    /// each other need barriers of their own. The GPU has finished the previous call's work, so the node may write its own
    /// shared buffers and reuse its textures.
    void (*encode)(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4FramePass *pass);
    /// Frame Graph task, once per frame, after a successful `prepare`; must not block: resources of its own the GPU uses,
    /// made resident for the frame; the same set until `destroy`. NULL if none.
    FlowMTLResidencySet (*residency_set)(void *ctx);
    /// FLOW_CAP_FRAME_NODE_WINDOW, as the two below; read once, when the node is added, which fails if they are not 0
    /// without it: how many frames before and after its input `encode` reads, at most FLOW_FRAME_WINDOW_MAX each.
    uint32_t frames_before;
    uint32_t frames_after;
    /// 1 for a node, such as an interpolator, whose output at an input frame's time, or with no next frame to go toward, is
    /// that input frame: Flow then returns it without `encode`. Applies only if the output's spec is the input's but for the
    /// frame rate.
    uint8_t passes_input_frames;
} FlowMetal4FilterNode;

// MARK: Node types

/// FlowNodeType.graph: the graph its entries run in, and the list users add them to. FLOW_NODE_GRAPH_FRAME
/// (render.frame-nodes) needs FLOW_CAP_FRAME_NODE, else FLOW_ERROR_INCOMPATIBLE.
#define FLOW_NODE_GRAPH_FRAME 0
/// render.display-nodes.
#define FLOW_NODE_GRAPH_DISPLAY 1

/// From Flow: where FlowNodeType.make adds the nodes of an entry, those of the type's graph. Valid only during that
/// `make`.
typedef struct FlowNodeSink_r2 {
    uint32_t size;
    void *ctx;
    /// A Display Graph node, as FlowComponentRegistry.register_display_node takes one (with its capabilities), under `id`:
    /// FlowHost.module_id, a dot, and a name, which entries of the type may share. Flow copies it and its runtime
    /// interface; on an error the module keeps the node. Its `destroy` runs on the main thread once Flow no longer uses
    /// the entry's nodes, e.g. the entry was removed or made again, as for a registered node after `deactivate`.
    int32_t (*add_display_node)(void *ctx, FlowStr id, const FlowDisplayNode *node, FlowError *error);
    /// FLOW_CAP_FRAME_NODE, and the runtime's capability (FLOW_CAP_FRAME_NODE_METAL4): a Frame Graph node under `id`, as
    /// in `add_display_node`. Entries of the Frame Graph run their nodes in the list's order.
    int32_t (*add_frame_node)(void *ctx, FlowStr id, const FlowFrameNode *node, FlowError *error);
} FlowNodeSink;

/// A kind of node users add to render.display-nodes or render.frame-nodes (docs/architecture/rendering.md#node-types-and-parameters),
/// each entry an instance with its own arguments, e.g. a shader with its settings; registered with
/// FlowComponentRegistry.register_node_type (FLOW_CAP_NODE_TYPE) and listed in render.node-types. Its nodes run on
/// FLOW_RUNTIME_METAL4. `title`, `graph`, and `parameters` are read once at registration.
///
/// `parameters` is a JSON array of the keys of its entries besides `type` and `bypass`, in order, as MCP lists them in
/// render.node-types:
///   [{"name": "passes", "title": "Passes", "kind": "integer", "minimum": 1, "maximum": 3, "default": 1},
///    {"name": "label", "title": "Label", "kind": "choice", "choices": ["a", "b"], "default": "a"}]
/// Kinds: boolean, integer and number (with `minimum` and `maximum`, to which values are clamped), and choice (a string
/// among `choices`); `title` is English. `arguments` is a JSON object of an entry's value of every parameter, by name,
/// normalized so: {"label": "a", "passes": 2}.
typedef struct FlowNodeType_r1 {
    uint32_t size;
    void *ctx;
    FlowStr title;
    /// FLOW_NODE_GRAPH_*.
    int32_t graph;
    FlowStr parameters;
    /// Any thread but the main one, possibly several at once; may block, e.g. to compile: adds the nodes of an entry with
    /// `arguments` to `sink`, in the order they run (within a hook for the Display Graph). Fail to leave the entry out;
    /// Flow's statistics show the message. Flow makes a Frame Graph entry again each time it builds the graph, e.g. for
    /// each file it opens.
    int32_t (*make)(void *ctx, FlowStr arguments, const FlowNodeSink *sink, FlowError *error);
    /// Display Graph only. Main thread; must not block: 1 if `nodes` (the ctx of each node `make` added for an entry, in
    /// order) take the entry's changed `arguments` instead of a new `make`. They then receive them in
    /// FlowDisplayNode.configure's context and must not change what `encode` reads, which an earlier plan may still use.
    /// 0 to make the entry again; NULL if always.
    uint8_t (*update)(void *ctx, void *const *nodes, uint32_t count, FlowStr arguments);
    void (*destroy)(void *ctx);
} FlowNodeType;

// MARK: Module

/// Identifies a component.
typedef struct FlowComponentInfo_r1 {
    uint32_t size;
    /// Stable id: FlowHost.module_id, a dot, and a name, e.g. `com.example.av1.decoder`.
    FlowStr id;
    /// Media sources: the lowercased URL schemes they open, e.g. `smb`.
    const FlowStr *schemes;
    uint32_t scheme_count;
} FlowComponentInfo;

/// From Flow: registers the module's components. Main thread, from `activate` until `deactivate`; afterwards
/// FLOW_ERROR_REVOKED. Each function needs its capability in both FlowHost.capabilities and FlowModule.uses. Flow
/// copies `info` and the factory, and calls the factory's `destroy` when it no longer uses it, on any thread, after
/// every other call returned and every object it made was destroyed. On an error the module keeps the factory.
typedef struct FlowComponentRegistry_r3 {
    uint32_t size;
    void *ctx;
    int32_t (*register_media_source)(void *ctx, const FlowComponentInfo *info, const FlowMediaSourceFactory *factory,
                                     FlowError *error);
    int32_t (*register_demuxer)(void *ctx, const FlowComponentInfo *info, const FlowDemuxerFactory *factory,
                                FlowError *error);
    int32_t (*register_video_decoder)(void *ctx, const FlowComponentInfo *info, const FlowVideoDecoderFactory *factory,
                                      FlowError *error);
    int32_t (*register_audio_decoder)(void *ctx, const FlowComponentInfo *info, const FlowAudioDecoderFactory *factory,
                                      FlowError *error);
    int32_t (*register_subtitle_decoder)(void *ctx, const FlowComponentInfo *info,
                                         const FlowSubtitleDecoderFactory *factory, FlowError *error);
    /// FLOW_CAP_DISPLAY_NODE, and the runtime's capability (FLOW_CAP_DISPLAY_NODE_METAL4, for a sampler
    /// FLOW_CAP_DISPLAY_SAMPLER_METAL4). The node's `destroy` runs on the main thread, and the node may still be called
    /// after `deactivate` until then.
    int32_t (*register_display_node)(void *ctx, const FlowComponentInfo *info, const FlowDisplayNode *node,
                                     FlowError *error);
    /// FLOW_CAP_VOCABULARY_PROPERTY: a property (docs/properties.md) of the module's, until `deactivate`; settings.json,
    /// MCP, and input.conf set it, and the module's nodes read it through their descriptor's "properties". `descriptor`
    /// is a JSON object:
    ///   {"name": "com.example.strength", "type": "double", "default": 40, "minimum": 0, "maximum": 100,
    ///    "savable": true, "summary": "Strength, 0 ... 100 (clamped)."}
    ///   {"name": "com.example.mode", "type": "choice", "choices": ["fast", "best"], "default": "fast", "summary": "..."}
    /// `name` starts with FlowHost.module_id and a dot. Types: bool, int, double, string, and choice (a string among
    /// `choices`). `default` is of the type, within the range; int and double clamp values to the optional `minimum` and
    /// `maximum`. `savable` (false if missing) lets settings.json hold it; `summary` is one English sentence.
    /// FLOW_ERROR_DUPLICATE if a property of the name exists.
    int32_t (*register_property)(void *ctx, FlowStr descriptor, FlowError *error);
    /// FLOW_CAP_NODE_TYPE: a node type whose entries name `info->id` in `type`. FLOW_ERROR_FAILED with the reason if
    /// `parameters` is invalid, e.g. two of one name or one named `type` or `bypass`.
    int32_t (*register_node_type)(void *ctx, const FlowComponentInfo *info, const FlowNodeType *type, FlowError *error);
} FlowComponentRegistry;

/// The module, filled by the entry point.
typedef struct FlowModule_r1 {
    uint32_t size;
    void *ctx;
    /// FLOW_CAP_* the module uses; valid while the module is loaded.
    const FlowStr *uses;
    uint32_t use_count;
    /// Main thread: registers everything through `registry`. Called again after `deactivate` when re-enabled.
    int32_t (*activate)(void *ctx, const FlowComponentRegistry *registry, FlowError *error);
    /// Main thread: releases module-level state; Flow revokes the registrations. NULL if there is none.
    void (*deactivate)(void *ctx);
    /// Once the module is retired (uninstalled or upgraded) while Flow runs, never at quit: after `deactivate` if it was
    /// active, and after every factory and node it registered, object those made, and FlowRef from `ref_make` was destroyed; on
    /// any thread. The module stays loaded but is not activated again in this process. CF objects it gave Flow, such as
    /// pixel buffers from its pool, may outlive this call, so their release must not depend on what it frees. NULL if
    /// there is nothing to free.
    void (*destroy)(void *ctx);
} FlowModule;

/// The entry point of ABI major 0: a module defines it with this signature and default visibility.
typedef int32_t (*FlowModuleEntry)(const FlowHost *host, FlowModule *module, FlowError *error);

// Swift modules define the entry with @_cdecl; a declaration seen by Swift would clash with it.
#ifndef __swift__
/// Main thread, once per process: fills `module`. Returns FLOW_ERROR_INCOMPATIBLE if `host` lacks a capability the
/// module needs.
__attribute__((visibility("default"))) int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error);
#endif

#ifdef __cplusplus
}
#endif

#endif
