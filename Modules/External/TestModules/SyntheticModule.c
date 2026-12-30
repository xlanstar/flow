// The C example of SDK/conformance/SPEC.md, for FlowExternalTests, IntegrationTests, and Micro; with TEST_NODE, its nodes
// are SyntheticNode.m's, linked in. Tests build it with clang into a .flowmodule bundle and read what SPEC.md records
// through flow_test_counter and flow_test_text.
//
// Beyond SPEC.md, for the ABI's edge cases: test://short-audio's audio format is sized as by a header without
// block_align; test://small-source opens test://media through the opener into a FlowMediaSource too small to hold
// `destroy`, counting Flow's refusal in "open_too_small_refused"; the video decoder pushes a frame without a pixel buffer
// for a packet starting with 'N', and for one starting with 'P' the one pixel buffer it reuses, so decoding it allocates
// nothing; for 'F', 'W', and 'M' a new 64x48 buffer: full-range NV12, BGRA, and NV12 not IOSurface-backed; the binary
// also exports flow_module_v1, which aborts.
//
// Defines: TEST_NO_SUBTITLE_USE leaves subtitle.decoder out of FlowModule.uses; TEST_ACTIVATE_FAILS makes activate
// fail, TEST_ACTIVATE_CRASHES crash, and TEST_ACTIVATE_HANGS never return; TEST_LOADING_RECORD, a quoted path, counts
// in "loading_recorded" each entry and activate call during which that file holds the module's id and a process id;
// TEST_NODE also uses the capabilities of nodes and node types and registers the nodes and the types; with
// TEST_NO_PROBE, all but probe, whose NATIVE binding adds a pass to the plan even where it is left out, with
// TEST_NO_BROKEN all but broken, and with TEST_NO_SAMPLER all but the sampler, which adds one, and whose function the
// library lacks with TEST_SAMPLER_NO_FUNCTION; inversion makes broken nodes for label b with TEST_LABEL_B_BREAKS, and
// fails for it with TEST_LABEL_B_FAILS, and with TEST_LABEL_CHECKED its nodes return an empty output unless configure's
// context has the label of their entry; frame-invert's prepare fails with TEST_FRAME_INVERT_FAILS, and frame-blend's
// encode aborts with TEST_FRAME_BLEND_TRAPS; with TEST_SAMPLER_ONLY, only the sampler, using no capability of the other nodes; with TEST_INVERT_ONLY, only invert, at
// TEST_INVERT_HOOK, a quoted hook, instead of main, whose configure fails with TEST_INVERT_LEFT_OUT, returns the
// context's scaledSize with TEST_INVERT_SCALED and an output Flow refuses with TEST_INVERT_EMPTY_OUTPUT,
// TEST_INVERT_ONE_CHANNEL, or after `scale` TEST_INVERT_OFFSET, and whose encode allocates with TEST_INVERT_ALLOCATES,
// writes nothing with TEST_INVERT_SKIPS_OUTPUT, ends with a barrier with TEST_INVERT_BARRIERS, and never returns
// without Metal's validation with TEST_INVERT_HANGS_UNVALIDATED; TEST_LEAK_REF makes a FlowRef in activate and never
// releases it, so FlowModule.destroy never runs; TEST_WRITES_STORAGE makes activate write a file into its storage
// directory, failing if it cannot.
#include "flow_module.h"
#ifdef TEST_NODE
#include "SyntheticNode.h"
#endif

#include <CoreFoundation/CoreFoundation.h>
#include <CoreVideo/CoreVideo.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// MARK: Counters

enum {
    COUNTER_ENTRY,
    COUNTER_ACTIVATE,
    COUNTER_DEACTIVATE,
    COUNTER_HOST_CAPABILITIES,
    COUNTER_REGISTER_SOURCE,
    COUNTER_REGISTER_DEMUXER,
    COUNTER_REGISTER_VIDEO,
    COUNTER_REGISTER_AUDIO,
    COUNTER_REGISTER_SUBTITLE,
    COUNTER_REGISTER_STRENGTH,
    COUNTER_FACTORY_DESTROY,
    COUNTER_SOURCE_DESTROY,
    COUNTER_DEMUXER_DESTROY,
    COUNTER_VIDEO_DESTROY,
    COUNTER_AUDIO_DESTROY,
    COUNTER_SUBTITLE_DESTROY,
    COUNTER_PACKET_RELEASE,
    COUNTER_SOURCE_CANCEL,
    COUNTER_DEMUXER_CANCEL,
    COUNTER_ENABLED_TRACKS,
    COUNTER_HELD_FRAMES,
    COUNTER_BACKGROUND,
    COUNTER_VIDEO_FLUSH,
    COUNTER_OPENED,
    COUNTER_OPEN_FAILED,
    COUNTER_LOADING_RECORDED,
    COUNTER_OPEN_TOO_SMALL_REFUSED,
    COUNTER_MODULE_DESTROY,
    COUNTER_USED_AFTER_DESTROY,
    COUNTER_COUNT
};

static const char *const counter_names[COUNTER_COUNT] = {
    "entry", "activate", "deactivate", "host_capabilities", "register_source", "register_demuxer", "register_video",
    "register_audio", "register_subtitle", "register_strength", "factory_destroy", "source_destroy", "demuxer_destroy", "video_destroy",
    "audio_destroy", "subtitle_destroy", "packet_release", "source_cancel", "demuxer_cancel", "enabled_tracks",
    "held_frames", "background", "video_flush", "opened", "open_failed", "loading_recorded",
    "open_too_small_refused", "module_destroy", "used_after_destroy",
};

static _Atomic int64_t counters[COUNTER_COUNT];

static void count(int counter) { atomic_fetch_add(&counters[counter], 1); }

static _Atomic int destroyed;

/// Counts in "used_after_destroy" a call Flow makes after FlowModule.destroy, including a second destroy.
static void check_alive(void) {
    if (atomic_load(&destroyed)) count(COUNTER_USED_AFTER_DESTROY);
}

#ifdef TEST_NODE
void synthetic_check_alive(void) { check_alive(); }
#endif

static char register_failure[256];

__attribute__((visibility("default"))) int64_t flow_test_counter(const char *name) {
    for (int index = 0; index < COUNTER_COUNT; index++) {
        if (strcmp(name, counter_names[index]) == 0) return atomic_load(&counters[index]);
    }
#ifdef TEST_NODE
    return synthetic_node_counter(name);
#else
    return -1;
#endif
}

static const FlowHost *host;
static char storage_path[1024];
static char open_failure[256];
static char module_id[256];

/// "storage": the directory storage_directory returned; "open_failure": the message of the opener's failure;
/// "module_id": FlowHost.module_id; "register_failure": the message of the last registration that failed.
__attribute__((visibility("default"))) const char *flow_test_text(const char *name) {
    if (strcmp(name, "storage") == 0) return storage_path;
    if (strcmp(name, "open_failure") == 0) return open_failure;
    if (strcmp(name, "module_id") == 0) return module_id;
    if (strcmp(name, "register_failure") == 0) return register_failure;
#ifdef TEST_NODE
    const char *text = synthetic_node_text(name);
    if (text) return text;
#endif
    return "";
}

/// `text` into `buffer`, NUL-terminated and cut to fit.
static void copy_text(char *buffer, size_t size, FlowStr text) {
    size_t length = text.length < size - 1 ? (size_t)text.length : size - 1;
    if (length > 0) memcpy(buffer, text.data, length);
    buffer[length] = 0;
}

#ifdef TEST_NODE
void synthetic_registration_failed(FlowStr message) { copy_text(register_failure, sizeof(register_failure), message); }
#endif

static int same(FlowStr text, const char *literal) {
    return text.length == strlen(literal) && memcmp(text.data, literal, text.length) == 0;
}

static int32_t fail(FlowError *error, int32_t code, const char *message) {
    FlowStr text = {message, strlen(message)};
    host->error_set(host->ctx, error, text);
    return code;
}

// MARK: Media source

typedef struct Source {
    char url[256];
    uint64_t url_length;
    uint8_t bytes[9];
    _Atomic int cancelled;
} Source;

static FlowStr source_url(void *ctx) {
    Source *source = ctx;
    FlowStr url = {source->url, source->url_length};
    return url;
}

static uint8_t source_is_seekable(void *ctx) {
    (void)ctx;
    return 1;
}

static int64_t source_length(void *ctx) {
    (void)ctx;
    return 9;
}

static int64_t source_read(void *ctx, void *buffer, uint64_t count_, int64_t offset, FlowError *error) {
    Source *source = ctx;
    if (atomic_load(&source->cancelled)) return fail(error, FLOW_ERROR_FAILED, "cancelled");
    if (offset < 0) return fail(error, FLOW_ERROR_FAILED, "negative offset");
    if (offset >= 9) return 0;
    uint64_t available = 9 - (uint64_t)offset;
    uint64_t length = count_ < available ? count_ : available;
    memcpy(buffer, source->bytes + offset, length);
    return (int64_t)length;
}

static void source_cancel(void *ctx) {
    Source *source = ctx;
    atomic_store(&source->cancelled, 1);
    count(COUNTER_SOURCE_CANCEL);
}

static void source_destroy(void *ctx) {
    check_alive();
    free(ctx);
    count(COUNTER_SOURCE_DESTROY);
}

static int32_t source_open(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error) {
    check_alive();
    (void)ctx;
    if (same(url, "test://fail")) return fail(error, FLOW_ERROR_FAILED, "cannot open test://fail");
    if (url.length >= sizeof(((Source *)0)->url)) return fail(error, FLOW_ERROR_FAILED, "URL too long");
    Source *state = calloc(1, sizeof(Source));
    memcpy(state->url, url.data, url.length);
    state->url_length = url.length;
    memcpy(state->bytes, same(url, "test://other") ? "NOTFLOW!" : "FLOWTEST", 8);
    state->bytes[8] = same(url, "test://static") ? 255 : same(url, "test://long") ? 25 : 4;
    source->ctx = state;
    source->url = source_url;
    source->is_seekable = source_is_seekable;
    source->length = source_length;
    source->read = source_read;
    source->cancel = source_cancel;
    source->destroy = source_destroy;
    return FLOW_OK;
}

static void factory_destroy(void *ctx) {
    check_alive();
    (void)ctx;
    count(COUNTER_FACTORY_DESTROY);
}

// MARK: Demuxer

typedef struct Demuxer {
    const FlowMediaSource *source;
    int packets_per_track;
    int next;
    int read;
    int broken;
    int short_audio;
    /// test://static: the reference every packet shares.
    FlowRef *shared;
    int enabled[3];
    _Atomic int cancelled;
} Demuxer;

static const uint8_t extradata[] = {1, 2, 3, 4};
static const uint8_t font[] = {'t', 't', 'f'};
static const char ass_header[] = "[Script Info]\nScriptType: v4.00+\n";

static uint32_t demuxer_track_count(void *ctx) {
    (void)ctx;
    return 3;
}

static void demuxer_track(void *ctx, uint32_t index, FlowTrack *track) {
    const Demuxer *demuxer = ctx;
    static FlowHDRMetadata hdr = {
        sizeof(FlowHDRMetadata), 1000, 400, {0.708, 0.292, 0.170, 0.797, 0.131, 0.046, 0.3127, 0.3290}, 0.005, 1000,
    };
    static FlowVideoFormat video;
    static FlowAudioFormat audio;
    static FlowSubtitleFormat subtitle;
    video = (FlowVideoFormat){
        .size = sizeof(FlowVideoFormat), .codec_tag = 0x66747374, .codec = FLOW_STR("flowtest"), .profile = 1,
        .level = -1, .bit_depth = 8, .chroma_bit_depth = 8, .width = 64, .height = 48, .rotation = 90,
        .pixel_aspect_numerator = 4, .pixel_aspect_denominator = 3, .frame_rate_numerator = 25,
        .frame_rate_denominator = 1, .reorder_depth = 1, .chroma_format = FLOW_CHROMA_SUBSAMPLED,
        .chroma_log2_horizontal = 1, .chroma_log2_vertical = 1, .color_primaries = 9, .color_transfer = 16,
        .color_matrix = 9, .color_range = FLOW_COLOR_RANGE_FULL, .chroma_location = 2, .mirrored = 1, .hdr = &hdr,
        .extradata = extradata, .extradata_size = sizeof(extradata),
    };
    // test://short-audio: written as by a module built against a header without block_align, which Flow reads as 0.
    audio = (FlowAudioFormat){
        .size = demuxer->short_audio ? offsetof(FlowAudioFormat, block_align) : sizeof(FlowAudioFormat),
        .codec = FLOW_STR("flowtest-pcm"), .sample_rate = 48000,
        .channel_count = 2, .channel_mask = 3, .block_align = 8, .extradata = extradata, .extradata_size = 4,
    };
    subtitle = (FlowSubtitleFormat){
        .size = sizeof(FlowSubtitleFormat), .codec = FLOW_STR("flowtest-ass"), .width = 640, .height = 480,
        .extradata = (const uint8_t *)ass_header, .extradata_size = sizeof(ass_header) - 1,
    };
    track->index = (int32_t)index;
    track->duration = (FlowTime){1, 1};
    switch (index) {
    case 0:
        track->kind = FLOW_TRACK_VIDEO;
        track->video = &video;
        track->is_default = 1;
        track->language = FLOW_STR("en");
        track->title = FLOW_STR("Synthetic");
        break;
    case 1:
        track->kind = FLOW_TRACK_AUDIO;
        track->audio = &audio;
        break;
    default:
        track->kind = FLOW_TRACK_SUBTITLE;
        track->subtitle = &subtitle;
        break;
    }
}

static uint32_t demuxer_attachment_count(void *ctx) {
    (void)ctx;
    return 1;
}

static void demuxer_attachment(void *ctx, uint32_t index, FlowAttachment *attachment) {
    (void)ctx;
    (void)index;
    attachment->name = FLOW_STR("font.ttf");
    attachment->mime_type = FLOW_STR("font/ttf");
    attachment->data = font;
    attachment->data_size = sizeof(font);
}

static void demuxer_set_enabled_tracks(void *ctx, const int32_t *indices, uint32_t count_) {
    Demuxer *demuxer = ctx;
    memset(demuxer->enabled, 0, sizeof(demuxer->enabled));
    for (uint32_t index = 0; index < count_; index++) {
        if (indices[index] >= 0 && indices[index] < 3) demuxer->enabled[indices[index]] = 1;
    }
    count(COUNTER_ENABLED_TRACKS);
}

static void packet_release(void *object) {
    check_alive();
    free(object);
    count(COUNTER_PACKET_RELEASE);
}

/// test://static: the shared reference's release, which frees nothing.
static void shared_release(void *object) {
    (void)object;
    check_alive();
    count(COUNTER_PACKET_RELEASE);
}

static int32_t demuxer_read_packet(void *ctx, FlowPacket *packet, FlowError *error) {
    Demuxer *demuxer = ctx;
    if (atomic_load(&demuxer->cancelled)) return fail(error, FLOW_ERROR_FAILED, "cancelled");
    if (demuxer->broken && demuxer->read == 2) return fail(error, FLOW_ERROR_FAILED, "broken stream");
    for (;;) {
        if (demuxer->next >= demuxer->packets_per_track * 3) return FLOW_END_OF_STREAM;
        int index = demuxer->next / 3, track = demuxer->next % 3;
        demuxer->next++;
        if (!demuxer->enabled[track]) continue;
        static uint8_t shared_bytes[4 + 8];
        uint8_t *bytes = demuxer->shared ? shared_bytes : calloc(1, 4 + 8);
        bytes[0] = (uint8_t)index;
        bytes[1] = (uint8_t)track;
        packet->track_index = track;
        packet->pts = (FlowTime){index, 25};
        packet->dts = (FlowTime){index, 25};
        packet->duration = (FlowTime){1, 25};
        packet->bytes = bytes;
        packet->byte_count = 4;
        if (demuxer->shared) {
            host->ref_retain(host->ctx, demuxer->shared);
            packet->owner = demuxer->shared;
        } else {
            packet->owner = host->ref_make(host->ctx, bytes, packet_release);
        }
        packet->padding = 8;
        packet->trim_start = track == 1 && index == 0 ? 2 : 0;
        packet->is_keyframe = 1;
        demuxer->read++;
        return FLOW_OK;
    }
}

static int32_t demuxer_seek(void *ctx, FlowTime time, int32_t mode, FlowError *error) {
    Demuxer *demuxer = ctx;
    (void)mode;
    int64_t index = time.timescale > 0 ? time.value * 25 / time.timescale : 0;
    if (index > demuxer->packets_per_track) return fail(error, FLOW_ERROR_FAILED, "seek past the end");
    demuxer->next = (int)(index < 0 ? 0 : index) * 3;
    return FLOW_OK;
}

static void demuxer_cancel(void *ctx) {
    Demuxer *demuxer = ctx;
    atomic_store(&demuxer->cancelled, 1);
    count(COUNTER_DEMUXER_CANCEL);
}

static void demuxer_destroy(void *ctx) {
    check_alive();
    Demuxer *demuxer = ctx;
    if (demuxer->shared) host->ref_release(host->ctx, demuxer->shared);
    free(ctx);
    count(COUNTER_DEMUXER_DESTROY);
}

static int32_t read_header(const FlowMediaSource *source, uint8_t header[9]) {
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    int64_t length = source->read(source->ctx, header, 9, 0, &error);
    host->error_clear(host->ctx, &error);
    return length == 9 && memcmp(header, "FLOWTEST", 8) == 0;
}

static int32_t demuxer_probe(void *ctx, const FlowMediaSource *source) {
    check_alive();
    (void)ctx;
    uint8_t header[9];
    return read_header(source, header) ? FLOW_PROBE_CERTAIN : FLOW_PROBE_UNSUPPORTED;
}

/// test://opener: opens test://media and test://fail through the opener, as a playlist would its segments.
static void use_opener(const FlowMediaOpener *opener) {
    FlowMediaSource opened = {.size = sizeof(FlowMediaSource)};
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    if (opener->open(opener->ctx, FLOW_STR("test://media"), &opened, &error) == FLOW_OK) {
        uint8_t header[9];
        if (read_header(&opened, header)) count(COUNTER_OPENED);
        opened.destroy(opened.ctx);
    }
    if (opener->open(opener->ctx, FLOW_STR("test://fail"), &opened, &error) != FLOW_OK) {
        count(COUNTER_OPEN_FAILED);
        copy_text(open_failure, sizeof(open_failure), error.message);
    }
    host->error_clear(host->ctx, &error);
}

/// test://small-source: opens into a FlowMediaSource of a header that ends before `destroy`, which Flow must refuse.
static void use_small_source(const FlowMediaOpener *opener) {
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    FlowMediaSource small = {.size = offsetof(FlowMediaSource, cancel)};
    if (opener->open(opener->ctx, FLOW_STR("test://media"), &small, &error) != FLOW_OK && small.ctx == NULL) {
        count(COUNTER_OPEN_TOO_SMALL_REFUSED);
    }
    host->error_clear(host->ctx, &error);
}

static int32_t demuxer_make(void *ctx, const FlowMediaSource *source, const FlowMediaOpener *opener, FlowDemuxer *demuxer,
                            FlowError *error) {
    check_alive();
    (void)ctx;
    uint8_t header[9];
    if (!read_header(source, header)) return fail(error, FLOW_ERROR_FAILED, "not synthetic media");
    FlowStr url = source->url(source->ctx);
    if (same(url, "test://opener")) use_opener(opener);
    if (same(url, "test://small-source")) use_small_source(opener);
    Demuxer *state = calloc(1, sizeof(Demuxer));
    state->source = source;
    state->packets_per_track = header[8];
    state->broken = same(url, "test://broken");
    state->short_audio = same(url, "test://short-audio");
    if (same(url, "test://static")) state->shared = host->ref_make(host->ctx, NULL, shared_release);
    demuxer->ctx = state;
    demuxer->track_count = demuxer_track_count;
    demuxer->track = demuxer_track;
    demuxer->attachment_count = demuxer_attachment_count;
    demuxer->attachment = demuxer_attachment;
    demuxer->set_enabled_tracks = demuxer_set_enabled_tracks;
    demuxer->read_packet = demuxer_read_packet;
    demuxer->seek = demuxer_seek;
    demuxer->cancel = demuxer_cancel;
    demuxer->destroy = demuxer_destroy;
    return FLOW_OK;
}

// MARK: Video decoder

/// Holds back one frame, as a decoder that reorders does, with the reference to its packet's bytes.
typedef struct VideoDecoder {
    FlowFrameSink sink;
    CVPixelBufferPoolRef pool;
    uint32_t output_format;
    int has_held;
    FlowVideoFrame held;
    FlowRef *held_owner;
    /// Pushed again for every 'P' packet, so decoding one allocates nothing.
    CVPixelBufferRef reused;
} VideoDecoder;

static uint32_t video_output_format(void *ctx) { return ((VideoDecoder *)ctx)->output_format; }

static uint8_t video_output_is_native(void *ctx) {
    (void)ctx;
    return 1;
}

static int32_t video_output_delay(void *ctx) {
    (void)ctx;
    return 1;
}

static void video_release_held(VideoDecoder *decoder) {
    if (!decoder->has_held) return;
    CVPixelBufferRelease(decoder->held.pixel_buffer);
    host->ref_release(host->ctx, decoder->held_owner);
    decoder->has_held = 0;
}

static void video_push_held(VideoDecoder *decoder) {
    if (!decoder->has_held) return;
    decoder->sink.push(decoder->sink.ctx, &decoder->held);
    video_release_held(decoder);
}

/// Pushes a new buffer of `type` and releases it.
static int32_t video_push_made(VideoDecoder *decoder, const FlowPacket *packet, OSType type, int iosurface, FlowError *error) {
    CFDictionaryRef surface = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    const void *keys[] = {kCVPixelBufferIOSurfacePropertiesKey};
    const void *objects[] = {surface};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, objects, iosurface ? 1 : 0, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferRef buffer = NULL;
    CVReturn made = CVPixelBufferCreate(NULL, 64, 48, type, attributes, &buffer);
    CFRelease(attributes);
    CFRelease(surface);
    if (made != kCVReturnSuccess) return fail(error, FLOW_ERROR_FAILED, "no pixel buffer");
    FlowVideoFrame frame = {.size = sizeof(FlowVideoFrame), .generation = packet->generation, .pixel_buffer = buffer,
                            .pts = packet->pts, .duration = packet->duration};
    decoder->sink.push(decoder->sink.ctx, &frame);
    CVPixelBufferRelease(buffer);
    return FLOW_OK;
}

static int32_t video_decode(void *ctx, const FlowPacket *packet, FlowError *error) {
    VideoDecoder *decoder = ctx;
    uint8_t first = packet->byte_count > 0 ? packet->bytes[0] : 0;
    if (first == 'E') return fail(error, FLOW_ERROR_FAILED, "corrupt packet");
    if (first == 'R') return fail(error, FLOW_ERROR_RESET_REQUIRED, "lost the session");
    if (first == 'N') {
        FlowVideoFrame frame = {.size = sizeof(FlowVideoFrame), .pts = packet->pts};
        decoder->sink.push(decoder->sink.ctx, &frame);
        return FLOW_OK;
    }
    if (first == 'F') return video_push_made(decoder, packet, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 1, error);
    if (first == 'W') return video_push_made(decoder, packet, kCVPixelFormatType_32BGRA, 1, error);
    if (first == 'M') return video_push_made(decoder, packet, FLOW_PIXEL_FORMAT_NV12, 0, error);
    if (first == 'P') {
        if (!decoder->reused && CVPixelBufferPoolCreatePixelBuffer(NULL, decoder->pool, &decoder->reused) != kCVReturnSuccess) {
            return fail(error, FLOW_ERROR_FAILED, "no pixel buffer");
        }
        FlowVideoFrame frame = {.size = sizeof(FlowVideoFrame), .generation = packet->generation,
                                .pixel_buffer = decoder->reused, .pts = packet->pts, .duration = packet->duration};
        decoder->sink.push(decoder->sink.ctx, &frame);
        return FLOW_OK;
    }
    if (packet->is_discardable) return FLOW_OK;
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, decoder->pool, &buffer) != kCVReturnSuccess) {
        return fail(error, FLOW_ERROR_FAILED, "no pixel buffer");
    }
    CVPixelBufferLockBaseAddress(buffer, 0);
    *(uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buffer, 0) = first;
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    video_push_held(decoder);
    decoder->held = (FlowVideoFrame){
        .size = sizeof(FlowVideoFrame), .generation = packet->generation, .pixel_buffer = buffer, .pts = packet->pts,
        .duration = packet->duration, .rotation = 90, .pixel_aspect_numerator = 4, .pixel_aspect_denominator = 3,
        .color_primaries = 9, .color_transfer = 16, .color_matrix = 9, .color_range = FLOW_COLOR_RANGE_FULL,
        .chroma_location = 2, .mirrored = 1,
    };
    host->ref_retain(host->ctx, packet->owner);
    decoder->held_owner = packet->owner;
    decoder->has_held = 1;
    return FLOW_OK;
}

static int32_t video_drain(void *ctx, FlowError *error) {
    (void)error;
    video_push_held(ctx);
    return FLOW_OK;
}

static void video_flush(void *ctx) {
    video_release_held(ctx);
    count(COUNTER_VIDEO_FLUSH);
}

static void video_destroy(void *ctx) {
    check_alive();
    VideoDecoder *decoder = ctx;
    video_release_held(decoder);
    if (decoder->reused) CVPixelBufferRelease(decoder->reused);
    CVPixelBufferPoolRelease(decoder->pool);
    free(decoder);
    count(COUNTER_VIDEO_DESTROY);
}

static int accepts_nv12(const uint32_t *accepting, uint32_t accepting_count) {
    for (uint32_t index = 0; index < accepting_count; index++) {
        if (accepting[index] == FLOW_PIXEL_FORMAT_NV12) return 1;
    }
    return 0;
}

static int32_t video_support(void *ctx, const FlowVideoFormat *format, const uint32_t *accepting, uint32_t accepting_count,
                             FlowError *reason) {
    check_alive();
    (void)ctx;
    if (!same(format->codec, "flowtest") && !same(format->codec, "flowtest-bad")) {
        return fail(reason, FLOW_SUPPORT_NONE, "only flowtest");
    }
    if (!accepts_nv12(accepting, accepting_count)) return fail(reason, FLOW_SUPPORT_NONE, "NV12 is not accepted");
    return FLOW_SUPPORT_SOFTWARE;
}

static CVPixelBufferPoolRef make_pool(int32_t width, int32_t height) {
    int32_t values[] = {(int32_t)FLOW_PIXEL_FORMAT_NV12, width, height};
    CFNumberRef numbers[3];
    for (int index = 0; index < 3; index++) numbers[index] = CFNumberCreate(NULL, kCFNumberSInt32Type, &values[index]);
    CFDictionaryRef surface = CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    const void *keys[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey, kCVPixelBufferHeightKey,
                          kCVPixelBufferIOSurfacePropertiesKey};
    const void *objects[] = {numbers[0], numbers[1], numbers[2], surface};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, objects, 4, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(NULL, NULL, attributes, &pool);
    CFRelease(attributes);
    CFRelease(surface);
    for (int index = 0; index < 3; index++) CFRelease(numbers[index]);
    return pool;
}

static int32_t video_make(void *ctx, const FlowVideoDecoderConfiguration *configuration, const FlowFrameSink *sink,
                          FlowVideoDecoder *decoder, FlowError *error) {
    check_alive();
    (void)ctx;
    if (!accepts_nv12(configuration->accepting, configuration->accepting_count)) {
        return fail(error, FLOW_ERROR_FAILED, "NV12 is not accepted");
    }
    atomic_store(&counters[COUNTER_HELD_FRAMES], configuration->held_frames);
    if (configuration->background) count(COUNTER_BACKGROUND);
    VideoDecoder *state = calloc(1, sizeof(VideoDecoder));
    state->sink = *sink;
    state->pool = make_pool(configuration->format->width, configuration->format->height);
    // flowtest-bad: a layout the display never accepts, which Flow must refuse.
    state->output_format = same(configuration->format->codec, "flowtest-bad") ? 0x42475241u : FLOW_PIXEL_FORMAT_NV12;
    decoder->ctx = state;
    decoder->output_format = video_output_format;
    decoder->output_is_native = video_output_is_native;
    decoder->output_delay = video_output_delay;
    decoder->decode = video_decode;
    decoder->drain = video_drain;
    decoder->flush = video_flush;
    decoder->destroy = video_destroy;
    return FLOW_OK;
}

// MARK: Audio decoder

typedef struct AudioDecoder {
    FlowPCMSink sink;
    int32_t channels;
} AudioDecoder;

/// Four frames of `bytes[0] / 255` per packet, less its start trim.
static int32_t audio_decode(void *ctx, const FlowPacket *packet, FlowError *error) {
    AudioDecoder *decoder = ctx;
    uint8_t first = packet->byte_count > 0 ? packet->bytes[0] : 0;
    if (first == 'E') return fail(error, FLOW_ERROR_FAILED, "corrupt packet");
    if (packet->is_discardable) return FLOW_OK;
    float samples[4 * 8];
    int32_t frames = 4 - (packet->trim_start < 4 ? packet->trim_start : 4);
    for (int32_t index = 0; index < frames * decoder->channels; index++) samples[index] = (float)first / 255;
    decoder->sink.write(decoder->sink.ctx, samples, (uint64_t)(frames * decoder->channels), packet->pts);
    return FLOW_OK;
}

static int32_t audio_drain(void *ctx, FlowError *error) {
    (void)error;
    AudioDecoder *decoder = ctx;
    float tail[8] = {0};
    decoder->sink.write(decoder->sink.ctx, tail, (uint64_t)decoder->channels, (FlowTime){0, 0});
    return FLOW_OK;
}

static void audio_flush(void *ctx) { (void)ctx; }

static void audio_destroy(void *ctx) {
    check_alive();
    free(ctx);
    count(COUNTER_AUDIO_DESTROY);
}

static int32_t audio_support(void *ctx, const FlowAudioFormat *format, FlowError *reason) {
    check_alive();
    (void)ctx;
    return same(format->codec, "flowtest-pcm") ? FLOW_SUPPORT_SOFTWARE : fail(reason, FLOW_SUPPORT_NONE, "only flowtest-pcm");
}

static int32_t audio_make(void *ctx, const FlowAudioDecoderConfiguration *configuration, const FlowPCMSink *sink,
                          FlowAudioDecoder *decoder, FlowError *error) {
    check_alive();
    (void)ctx;
    if (configuration->output->channel_count < 1 || configuration->output->channel_count > 8) {
        return fail(error, FLOW_ERROR_FAILED, "1 to 8 channels");
    }
    AudioDecoder *state = calloc(1, sizeof(AudioDecoder));
    state->sink = *sink;
    state->channels = configuration->output->channel_count;
    decoder->ctx = state;
    decoder->decode = audio_decode;
    decoder->drain = audio_drain;
    decoder->flush = audio_flush;
    decoder->destroy = audio_destroy;
    return FLOW_OK;
}

static uint8_t audio_passthrough_format(void *ctx, const FlowAudioFormat *format, FlowPCMFormat *output) {
    check_alive();
    (void)ctx;
    if (!same(format->codec, "eac3")) return 0;
    output->sample_rate = 192000;
    output->channel_count = 2;
    output->passthrough = FLOW_STR("eac3");
    return 1;
}

// MARK: Subtitle decoder

typedef struct SubtitleDecoder {
    int32_t kind;
} SubtitleDecoder;

static int32_t subtitle_kind(void *ctx) { return ((SubtitleDecoder *)ctx)->kind; }

static FlowStr subtitle_ass_header(void *ctx) {
    (void)ctx;
    FlowStr header = {ass_header, sizeof(ass_header) - 1};
    return header;
}

static int32_t subtitle_decode(void *ctx, const FlowPacket *packet, const FlowSubtitleEventSink *events, FlowError *error) {
    SubtitleDecoder *decoder = ctx;
    uint8_t first = packet->byte_count > 0 ? packet->bytes[0] : 0;
    if (first == 'E') return fail(error, FLOW_ERROR_FAILED, "corrupt packet");
    if (decoder->kind == FLOW_SUBTITLE_ASS) {
        FlowASSEvent event = {sizeof(FlowASSEvent), packet->pts, packet->duration,
                              FLOW_STR("0,0,Default,,0,0,0,,Synthetic")};
        events->add_ass(events->ctx, &event);
    } else {
        static const uint8_t pixels[2 * 8] = {255, 255, 255, 255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255, 255};
        FlowBitmapRect rect = {sizeof(FlowBitmapRect), 10, 20, 2, 2, 8, pixels};
        const FlowBitmapRect *rects[] = {&rect};
        FlowBitmapEvent event = {sizeof(FlowBitmapEvent), packet->pts, {0, 0}, 640, 480, rects, 1};
        events->add_bitmap(events->ctx, &event);
    }
    return FLOW_OK;
}

static void subtitle_flush(void *ctx) { (void)ctx; }

static void subtitle_destroy(void *ctx) {
    check_alive();
    free(ctx);
    count(COUNTER_SUBTITLE_DESTROY);
}

static int32_t subtitle_support(void *ctx, const FlowSubtitleFormat *format, FlowError *reason) {
    check_alive();
    (void)ctx;
    if (same(format->codec, "flowtest-ass") || same(format->codec, "flowtest-bitmap")) return FLOW_SUPPORT_SOFTWARE;
    return fail(reason, FLOW_SUPPORT_NONE, "only flowtest-ass and flowtest-bitmap");
}

static int32_t subtitle_make(void *ctx, const FlowSubtitleFormat *format, FlowSubtitleDecoder *decoder, FlowError *error) {
    check_alive();
    (void)ctx;
    (void)error;
    SubtitleDecoder *state = calloc(1, sizeof(SubtitleDecoder));
    state->kind = same(format->codec, "flowtest-bitmap") ? FLOW_SUBTITLE_BITMAP : FLOW_SUBTITLE_ASS;
    decoder->ctx = state;
    decoder->kind = subtitle_kind;
    decoder->ass_header = subtitle_ass_header;
    decoder->decode = subtitle_decode;
    decoder->flush = subtitle_flush;
    decoder->destroy = subtitle_destroy;
    return FLOW_OK;
}

// MARK: Module

static const FlowComponentRegistry *saved_registry;

/// Registers a demuxer through the registry of the last activation, as a module that kept it would; the result.
__attribute__((visibility("default"))) int32_t flow_test_register_again(void) {
    static const FlowDemuxerFactory factory = {sizeof(FlowDemuxerFactory), NULL, demuxer_probe, demuxer_make, factory_destroy};
    FlowComponentInfo info = {sizeof(FlowComponentInfo), FLOW_STR("com.example.synthetic.late"), NULL, 0};
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    int32_t result = saved_registry->register_demuxer(saved_registry->ctx, &info, &factory, &error);
    host->error_clear(host->ctx, &error);
    return result;
}

/// Records the result and a failure's message; the module keeps and destroys a factory Flow refused.
static void registered(int counter, int32_t result, void (*destroy)(void *ctx), FlowError *error) {
    atomic_store(&counters[counter], result);
    if (result != FLOW_OK) {
        destroy(NULL);
        copy_text(register_failure, sizeof(register_failure), error->message);
    }
    host->error_clear(host->ctx, error);
}

static void check_loading_record(void) {
#ifdef TEST_LOADING_RECORD
    char text[64] = {0};
    FILE *file = fopen(TEST_LOADING_RECORD, "r");
    if (!file) return;
    size_t length = fread(text, 1, sizeof(text) - 1, file);
    fclose(file);
    const char *id = "com.example.synthetic\n";
    if (length > strlen(id) && memcmp(text, id, strlen(id)) == 0) {
        count(COUNTER_LOADING_RECORDED);
    }
#endif
}

static int32_t module_activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
    check_alive();
    (void)ctx;
    count(COUNTER_ACTIVATE);
    check_loading_record();
    saved_registry = registry;
    host->log(host->ctx, FLOW_LOG_DEFAULT, FLOW_STR("synthetic module activated"));
    FlowStr path = {NULL, 0};
    FlowError storage_error = {sizeof(FlowError), {NULL, 0}};
    if (host->storage_directory(host->ctx, &path, &storage_error) == FLOW_OK && path.length < sizeof(storage_path)) {
        memcpy(storage_path, path.data, path.length);
        storage_path[path.length] = 0;
    }
    host->error_clear(host->ctx, &storage_error);
#ifdef TEST_WRITES_STORAGE
    char written[sizeof(storage_path) + 16];
    snprintf(written, sizeof(written), "%s/activated", storage_path);
    FILE *file = fopen(written, "w");
    if (!file) return fail(error, FLOW_ERROR_FAILED, "cannot write into the storage directory");
    fclose(file);
#endif
#ifdef TEST_ACTIVATE_FAILS
    return fail(error, FLOW_ERROR_FAILED, "activation failed on purpose");
#endif
#ifdef TEST_ACTIVATE_CRASHES
    __builtin_trap();
#endif
#ifdef TEST_ACTIVATE_HANGS
    for (;;) sleep(1);
#endif
#ifdef TEST_LEAK_REF
    (void)host->ref_make(host->ctx, NULL, NULL);
#endif

    static const FlowStr schemes[] = {FLOW_STR("test"), FLOW_STR("TEST2")};
    static const FlowMediaSourceFactory source = {sizeof(FlowMediaSourceFactory), NULL, source_open, factory_destroy};
    static const FlowDemuxerFactory demuxer = {sizeof(FlowDemuxerFactory), NULL, demuxer_probe, demuxer_make, factory_destroy};
    static const FlowVideoDecoderFactory video = {sizeof(FlowVideoDecoderFactory), NULL, video_support, video_make,
                                                  factory_destroy};
    static const FlowAudioDecoderFactory audio = {sizeof(FlowAudioDecoderFactory), NULL, audio_support, audio_make,
                                                  audio_passthrough_format, factory_destroy};
    static const FlowSubtitleDecoderFactory subtitle = {sizeof(FlowSubtitleDecoderFactory), NULL, subtitle_support,
                                                        subtitle_make, factory_destroy};
    FlowComponentInfo info = {sizeof(FlowComponentInfo), FLOW_STR("com.example.synthetic.source"), schemes, 2};
    registered(COUNTER_REGISTER_SOURCE, registry->register_media_source(registry->ctx, &info, &source, error),
               factory_destroy, error);
    info = (FlowComponentInfo){sizeof(FlowComponentInfo), FLOW_STR("com.example.synthetic.demuxer"), NULL, 0};
    registered(COUNTER_REGISTER_DEMUXER, registry->register_demuxer(registry->ctx, &info, &demuxer, error),
               factory_destroy, error);
    info.id = FLOW_STR("com.example.synthetic.video");
    registered(COUNTER_REGISTER_VIDEO, registry->register_video_decoder(registry->ctx, &info, &video, error),
               factory_destroy, error);
    info.id = FLOW_STR("com.example.synthetic.audio");
    registered(COUNTER_REGISTER_AUDIO, registry->register_audio_decoder(registry->ctx, &info, &audio, error),
               factory_destroy, error);
    info.id = FLOW_STR("com.example.synthetic.subtitle");
    registered(COUNTER_REGISTER_SUBTITLE, registry->register_subtitle_decoder(registry->ctx, &info, &subtitle, error),
               factory_destroy, error);
    // A registry of a Flow before register_property ends before it.
    if (registry->size >= offsetof(FlowComponentRegistry, register_property) + sizeof(registry->register_property)) {
        FlowStr strength = FLOW_STR("{\"name\": \"com.example.synthetic.strength\", \"type\": \"double\", \"default\": 40, "
                                    "\"minimum\": 0, \"maximum\": 100, \"savable\": true, "
                                    "\"summary\": \"Strength of the example's nodes, 0 ... 100 (clamped).\"}");
        int32_t result = registry->register_property(registry->ctx, strength, error);
        atomic_store(&counters[COUNTER_REGISTER_STRENGTH], result);
        if (result != FLOW_OK) copy_text(register_failure, sizeof(register_failure), error->message);
        host->error_clear(host->ctx, error);
    }
#ifdef TEST_NODE
    synthetic_register_nodes(host, registry);
#endif
    return FLOW_OK;
}

static void module_deactivate(void *ctx) {
    check_alive();
    (void)ctx;
    count(COUNTER_DEACTIVATE);
}

static void module_destroy(void *ctx) {
    (void)ctx;
    check_alive();
    atomic_store(&destroyed, 1);
    count(COUNTER_MODULE_DESTROY);
}

int32_t flow_module_v0(const FlowHost *flow, FlowModule *module, FlowError *error) {
    static const FlowStr uses[] = {
        FLOW_STR(FLOW_CAP_MEDIA_SOURCE), FLOW_STR(FLOW_CAP_MEDIA_DEMUXER), FLOW_STR(FLOW_CAP_VIDEO_DECODER),
        FLOW_STR(FLOW_CAP_AUDIO_DECODER), FLOW_STR(FLOW_CAP_SUBTITLE_DECODER), FLOW_STR(FLOW_CAP_VOCABULARY_PROPERTY),
        FLOW_STR("x-unknown-to-flow"),
#ifdef TEST_NODE
        FLOW_STR(FLOW_CAP_DISPLAY_NODE), FLOW_STR(FLOW_CAP_DISPLAY_SAMPLER_METAL4),
#ifndef TEST_SAMPLER_ONLY
        FLOW_STR(FLOW_CAP_DISPLAY_NODE_METAL4), FLOW_STR(FLOW_CAP_DISPLAY_NODE_STATE), FLOW_STR(FLOW_CAP_NODE_TYPE),
        FLOW_STR(FLOW_CAP_FRAME_NODE), FLOW_STR(FLOW_CAP_FRAME_NODE_METAL4), FLOW_STR(FLOW_CAP_FRAME_NODE_WINDOW),
#endif
#endif
    };
    count(COUNTER_ENTRY);
    check_loading_record();
    host = flow;
    if (flow->size >= offsetof(FlowHost, module_id) + sizeof(FlowStr)) {
        copy_text(module_id, sizeof(module_id), flow->module_id);
    }
    atomic_store(&counters[COUNTER_HOST_CAPABILITIES], flow->capability_count);
    int found = 0;
    for (uint32_t index = 0; index < flow->capability_count; index++) {
        found |= same(flow->capabilities[index], FLOW_CAP_MEDIA_DEMUXER);
    }
    if (!found) return fail(error, FLOW_ERROR_INCOMPATIBLE, "Flow lacks " FLOW_CAP_MEDIA_DEMUXER);
    module->uses = uses;
#ifdef TEST_NO_SUBTITLE_USE
    // The capability list without subtitle.decoder: it sits before the last entry, which is kept.
    static const FlowStr without_subtitles[] = {
        FLOW_STR(FLOW_CAP_MEDIA_SOURCE), FLOW_STR(FLOW_CAP_MEDIA_DEMUXER), FLOW_STR(FLOW_CAP_VIDEO_DECODER),
        FLOW_STR(FLOW_CAP_AUDIO_DECODER), FLOW_STR(FLOW_CAP_VOCABULARY_PROPERTY), FLOW_STR("x-unknown-to-flow"),
    };
    module->uses = without_subtitles;
    module->use_count = 6;
#else
    module->use_count = sizeof(uses) / sizeof(uses[0]);
#endif
    module->activate = module_activate;
    module->deactivate = module_deactivate;
    module->destroy = module_destroy;
    return FLOW_OK;
}

/// An entry point of a major Flow does not support: never called.
__attribute__((visibility("default"))) int32_t flow_module_v1(const void *flow, void *module, void *error) {
    (void)flow;
    (void)module;
    (void)error;
    abort();
}
