// The nodes of SDK/conformance/SPEC.md for SyntheticModule.c, in Objective-C with ARC, so the tests also compile
// flow_module.h's Metal types. Beyond SPEC.md, for the ABI's edge cases: registering `unknown-runtime` and
// `bad-descriptor` fails, probe's descriptor has a key Flow does not know, an input 33 wide asks for more scratch
// textures than Flow has room for, and probe keeps its input's width as its state for each plan.
#include "SyntheticNode.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stddef.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// MARK: Counters

enum {
    COUNTER_REGISTER_INVERT,
    COUNTER_REGISTER_PROBE,
    COUNTER_REGISTER_BROKEN,
    COUNTER_REGISTER_UNKNOWN_RUNTIME,
    COUNTER_REGISTER_BAD_DESCRIPTOR,
    COUNTER_NODE_DESTROY,
    COUNTER_NODE_DESTROY_OFF_MAIN,
    COUNTER_INVERT_PREPARE,
    COUNTER_INVERT_ENCODE,
    COUNTER_BROKEN_PREPARE,
    COUNTER_PROBE_CONFIGURE,
    COUNTER_PROBE_SPEC_WIDTH,
    COUNTER_PROBE_SPEC_HEIGHT,
    COUNTER_PROBE_SPEC_FORMAT,
    COUNTER_PROBE_SPEC_OFFSET_Y,
    COUNTER_PROBE_QUALITY,
    COUNTER_PROBE_PREPARE,
    COUNTER_PROBE_ENCODE,
    COUNTER_PROBE_TEXTURES,
    COUNTER_PROBE_BINDINGS,
    COUNTER_PROBE_BINDING_OFFSET_Y,
    COUNTER_PROBE_BINDING_MULTIPLIER,
    COUNTER_PROBE_INPUT_OFFSET_X,
    COUNTER_PROBE_INPUT_MULTIPLIER,
    COUNTER_PROBE_UNIFORMS,
    COUNTER_PROBE_HEADROOM,
    COUNTER_PROBE_FRAME_INFO_LENGTH,
    COUNTER_PROBE_FRAME,
    COUNTER_PROBE_SCRATCH,
    COUNTER_PROBE_STATE,
    COUNTER_PROBE_STATES,
    COUNTER_PROBE_STATE_RELEASE_OFF_MAIN,
    COUNTER_PROBE_STATES_AT_DESTROY,
    COUNTER_REGISTER_INVERSION,
    COUNTER_INVERSION_MAKE,
    COUNTER_INVERSION_PASSES,
    COUNTER_INVERSION_UPDATE,
    COUNTER_INVERSION_DESTROY,
    COUNTER_REGISTER_SAMPLER,
    COUNTER_SAMPLER_PREPARE,
    COUNTER_SAMPLER_ENCODE,
    COUNTER_REGISTER_FRAME_INVERSION,
    COUNTER_FRAME_INVERSION_MAKE,
    COUNTER_FRAME_INVERSION_DESTROY,
    COUNTER_FRAME_INVERT_PREPARE,
    COUNTER_FRAME_INVERT_ENCODE,
    COUNTER_REGISTER_FRAME_BLEND,
    COUNTER_FRAME_BLEND_MAKE,
    COUNTER_FRAME_BLEND_DESTROY,
    COUNTER_FRAME_BLEND_PREPARE,
    COUNTER_FRAME_BLEND_ENCODE,
    COUNTER_FRAME_BLEND_WINDOW,
    COUNTER_FRAME_BLEND_POSITION,
    COUNTER_FRAME_BLEND_INDEX_STEP,
    COUNTER_COUNT
};

// probe_spec_* is configure's input; the rest of probe_*, and frame_blend_window and after, the last pass. Fractions are × 1000, rounded.
static const char *const counter_names[COUNTER_COUNT] = {
    "register_invert", "register_probe", "register_broken", "register_unknown_runtime", "register_bad_descriptor",
    "node_destroy", "node_destroy_off_main", "invert_prepare", "invert_encode", "broken_prepare", "probe_configure",
    "probe_spec_width", "probe_spec_height", "probe_spec_format", "probe_spec_offset_y", "probe_quality",
    "probe_prepare", "probe_encode", "probe_textures", "probe_bindings", "probe_binding_offset_y",
    "probe_binding_multiplier", "probe_input_offset_x", "probe_input_multiplier", "probe_uniforms", "probe_headroom",
    "probe_frame_info_length", "probe_frame", "probe_scratch", "probe_state", "probe_states",
    "probe_state_release_off_main", "probe_states_at_destroy", "register_inversion", "inversion_make", "inversion_passes",
    "inversion_update", "inversion_destroy", "register_sampler", "sampler_prepare", "sampler_encode",
    "register_frame_inversion", "frame_inversion_make", "frame_inversion_destroy", "frame_invert_prepare",
    "frame_invert_encode", "register_frame_blend", "frame_blend_make", "frame_blend_destroy", "frame_blend_prepare",
    "frame_blend_encode", "frame_blend_window", "frame_blend_position", "frame_blend_index_step",
};

static _Atomic int64_t counters[COUNTER_COUNT];

static void count(int counter) { atomic_fetch_add(&counters[counter], 1); }

static void store(int counter, int64_t value) { atomic_store(&counters[counter], value); }

int64_t synthetic_node_counter(const char *name) {
    for (int index = 0; index < COUNTER_COUNT; index++) {
        if (strcmp(name, counter_names[index]) == 0) return atomic_load(&counters[index]);
    }
    return -1;
}

/// The context JSON of probe's last configure.
static char probe_context[4096];
/// Invert.metallib in resources_directory; empty if that failed.
static char library_path[1024];

const char *synthetic_node_text(const char *name) {
    if (strcmp(name, "probe_context") == 0) return probe_context;
    if (strcmp(name, "library") == 0) return library_path;
    return NULL;
}

static const FlowHost *host;

static int32_t fail(FlowError *error, const char *message) {
    FlowStr text = {message, strlen(message)};
    host->error_set(host->ctx, error, text);
    return FLOW_ERROR_FAILED;
}

static void copy_spec(const FlowNodeSpec *input, FlowNodeTextures *textures) {
    uint32_t size = textures->output->size;
    *textures->output = *input;
    textures->output->size = size;
}

static void node_destroy(void *ctx) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_NODE_DESTROY);
    if (!pthread_main_np()) count(COUNTER_NODE_DESTROY_OFF_MAIN);
}

/// Guards what prepare makes, as it may run on several threads at once.
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;

/// The value of the JSON object `json` at `name`; nil if missing.
static id json_value(FlowStr json, NSString *name) {
    NSData *data = [NSData dataWithBytes:json.data length:(NSUInteger)json.length];
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:[NSDictionary class]] ? object[name] : nil;
}

// MARK: invert

static id<MTLDevice> invert_device;
static id<MTLComputePipelineState> invert_state;
static id<MTL4ArgumentTable> invert_table;
/// frame-invert's, as it may encode while invert does.
static id<MTL4ArgumentTable> frame_invert_table;

/// `ctx` is NULL, or the label of the entry that made the node.
static int32_t invert_configure(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures,
                                FlowError *error) {
    synthetic_check_alive();
    if (library_path[0] == 0 || access(library_path, R_OK) != 0) return fail(error, "no Invert.metallib");
#ifdef TEST_INVERT_LEFT_OUT
    return fail(error, "left out on purpose");
#endif
    copy_spec(input, textures);
#ifdef TEST_INVERT_EMPTY_OUTPUT
    textures->output->width = 0;
#endif
#ifdef TEST_INVERT_ONE_CHANNEL
    textures->output->pixel_format = FLOW_TEXTURE_FORMAT_R16F;
#endif
#ifdef TEST_INVERT_OFFSET
    textures->output->offset_x = 0.25;
#endif
    @autoreleasepool {
#ifdef TEST_INVERT_SCALED
        NSDictionary *size = json_value(context, @"scaledSize");
        textures->output->width = [size[@"width"] intValue];
        textures->output->height = [size[@"height"] intValue];
#endif
        if (ctx && ![json_value(context, @"arguments")[@"label"] isEqual:@((const char *)ctx)]) textures->output->width = 0;
    }
    return FLOW_OK;
}

static int32_t make_invert(id<MTLDevice> device, FlowError *error) {
    @autoreleasepool {
        NSError *failure = nil;
        id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:@(library_path)] error:&failure];
        id<MTLFunction> function = [library newFunctionWithName:@"flow_invert"];
        id<MTLComputePipelineState> state = function ? [device newComputePipelineStateWithFunction:function
                                                                                             error:&failure]
                                                     : nil;
        MTL4ArgumentTableDescriptor *descriptor = [[MTL4ArgumentTableDescriptor alloc] init];
        descriptor.maxTextureBindCount = 2;
        id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:descriptor error:&failure];
        id<MTL4ArgumentTable> frame_table = [device newArgumentTableWithDescriptor:descriptor error:&failure];
        if (!state || !table || !frame_table) return fail(error, "cannot make flow_invert");
        invert_device = device;
        invert_state = state;
        invert_table = table;
        frame_invert_table = frame_table;
        return FLOW_OK;
    }
}

/// flow_invert's pipeline for `device`, made once, for invert and frame-invert.
static int32_t prepare_invert(FlowMTLDevice device, FlowError *error) {
    os_unfair_lock_lock(&lock);
    int32_t result = FLOW_OK;
    if (!invert_state) {
        result = make_invert(device, error);
    } else if (invert_device.registryID != device.registryID) {
        result = fail(error, "made for another device");
    }
    os_unfair_lock_unlock(&lock);
    return result;
}

static int32_t invert_prepare(void *ctx, FlowMTLDevice device, FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_INVERT_PREPARE);
    return prepare_invert(device, error);
}

static void invert_encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_INVERT_ENCODE);
#ifdef TEST_INVERT_ALLOCATES
    void *volatile allocated = malloc(16);
    free(allocated);
#endif
#ifdef TEST_INVERT_HANGS_UNVALIDATED
    if (!getenv("MTL_DEBUG_LAYER")) {
        for (;;) sleep(1);
    }
#endif
#ifdef TEST_INVERT_SKIPS_OUTPUT
    return;
#endif
    [invert_table setTexture:pass->input.gpuResourceID atIndex:0];
    [invert_table setTexture:pass->output.gpuResourceID atIndex:1];
    [encoder setComputePipelineState:invert_state];
    [encoder setArgumentTable:invert_table];
    NSUInteger width = invert_state.threadExecutionWidth;
    NSUInteger height = invert_state.maxTotalThreadsPerThreadgroup / width / 2;
    [encoder dispatchThreads:MTLSizeMake(pass->output.width, pass->output.height, 1)
        threadsPerThreadgroup:MTLSizeMake(width, height > 0 ? height : 1, 1)];
#ifdef TEST_INVERT_BARRIERS
    [encoder barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch
                     visibilityOptions:MTL4VisibilityOptionDevice];
#endif
}

static const FlowMetal4Node invert_metal4 = {sizeof(FlowMetal4Node), invert_prepare, invert_encode, NULL};

#ifdef TEST_INVERT_HOOK
#define INVERT_DESCRIPTOR "{\"hook\": \"" TEST_INVERT_HOOK "\"}"
#else
#define INVERT_DESCRIPTOR "{\"hook\": \"main\", \"isPointwise\": true}"
#endif

static const FlowDisplayNode invert_node = {
    sizeof(FlowDisplayNode), NULL, FLOW_STR(FLOW_RUNTIME_METAL4), FLOW_STR(INVERT_DESCRIPTOR),
    invert_configure,        NULL, &invert_metal4,               node_destroy,
};

// MARK: probe

static id<MTLResidencySet> probe_residency;

/// Frees a state probe's configure made; Flow calls it on the main thread, before probe's destroy.
static void probe_state_release(void *ctx, void *state) {
    (void)ctx;
    synthetic_check_alive();
    free(state);
    atomic_fetch_sub(&counters[COUNTER_PROBE_STATES], 1);
    if (!pthread_main_np()) count(COUNTER_PROBE_STATE_RELEASE_OFF_MAIN);
}

static void probe_destroy(void *ctx) {
    store(COUNTER_PROBE_STATES_AT_DESTROY, atomic_load(&counters[COUNTER_PROBE_STATES]));
    node_destroy(ctx);
}

static int32_t probe_configure(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures,
                               FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_PROBE_CONFIGURE);
    store(COUNTER_PROBE_SPEC_WIDTH, input->width);
    store(COUNTER_PROBE_SPEC_HEIGHT, input->height);
    store(COUNTER_PROBE_SPEC_FORMAT, input->pixel_format);
    store(COUNTER_PROBE_SPEC_OFFSET_Y, llround(input->offset_y * 1000));
    size_t length = context.length < sizeof(probe_context) - 1 ? (size_t)context.length : sizeof(probe_context) - 1;
    memcpy(probe_context, context.data, length);
    probe_context[length] = 0;
    FlowNodeSpec *output = textures->output;
    output->width = input->width * 2;
    output->height = input->height;
    output->pixel_format = FLOW_TEXTURE_FORMAT_RGBA16F;
    output->offset_x = 0.25;
    output->offset_y = -0.5;
    // A single-channel statistic at a quarter of the input, and a full-size intermediate.
    textures->scratch[0]->width = input->width / 4;
    textures->scratch[0]->height = input->height / 4;
    textures->scratch[0]->format = FLOW_TEXTURE_FORMAT_R16F;
    textures->scratch[1]->width = input->width;
    textures->scratch[1]->height = input->height;
    textures->scratch[1]->format = FLOW_TEXTURE_FORMAT_RGBA32F;
    textures->scratch_count = input->width == 33 ? 33 : 2;
    // The plan's state: its input's width, which encode records.
    if (textures->size >= offsetof(FlowNodeTextures, state_release) + sizeof(textures->state_release)) {
        int64_t *state = malloc(sizeof *state);
        if (!state) return fail(error, "out of memory");
        *state = input->width;
        textures->state = state;
        textures->state_release = probe_state_release;
        count(COUNTER_PROBE_STATES);
    }
    return FLOW_OK;
}

static void probe_set_quality(void *ctx, int32_t level) {
    (void)ctx;
    store(COUNTER_PROBE_QUALITY, level);
}

static int32_t probe_prepare(void *ctx, FlowMTLDevice device, FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_PROBE_PREPARE);
    os_unfair_lock_lock(&lock);
    if (!probe_residency) {
        @autoreleasepool {
            probe_residency = [device newResidencySetWithDescriptor:[[MTLResidencySetDescriptor alloc] init] error:nil];
        }
    }
    os_unfair_lock_unlock(&lock);
    return probe_residency ? FLOW_OK : fail(error, "no residency set");
}

/// Records the pass; must not allocate, as on the Render thread.
static void probe_encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
    (void)ctx;
    (void)encoder;
    count(COUNTER_PROBE_ENCODE);
    int textures = pass->input != nil && pass->output != nil;
    for (uint32_t index = 0; index < pass->binding_count; index++) textures &= pass->bindings[index]->texture != nil;
    for (uint32_t index = 0; index < pass->scratch_count; index++) textures &= pass->scratch[index] != nil;
    store(COUNTER_PROBE_TEXTURES, textures);
    store(COUNTER_PROBE_BINDINGS, pass->binding_count);
    uint32_t scratch = pass->scratch_count;
    store(COUNTER_PROBE_SCRATCH, scratch * 1000 + (scratch > 0 ? pass->scratch[scratch - 1].width : 0));
    int has_state = pass->size >= offsetof(FlowMetal4NodePass, state) + sizeof(pass->state) && pass->state;
    store(COUNTER_PROBE_STATE, has_state ? *(const int64_t *)pass->state : -1);
    if (pass->binding_count > 1) {
        store(COUNTER_PROBE_BINDING_OFFSET_Y, llround(pass->bindings[1]->offset_y * 1000));
        store(COUNTER_PROBE_BINDING_MULTIPLIER, llround(pass->bindings[1]->multiplier * 1000));
    }
    store(COUNTER_PROBE_INPUT_OFFSET_X, llround(pass->input_offset_x * 1000));
    store(COUNTER_PROBE_INPUT_MULTIPLIER, llround(pass->input_multiplier * 1000));
    store(COUNTER_PROBE_UNIFORMS, pass->uniforms && pass->uniform_address ? pass->uniform_length : 0);
    store(COUNTER_PROBE_HEADROOM, llround(pass->headroom * 1000));
    store(COUNTER_PROBE_FRAME_INFO_LENGTH, pass->frame_info_length);
    // As a shader node passes FlowFrameInfo: its 48 bytes, what Flow did not pass zero.
    uint32_t length = pass->frame_info_length < 48 ? pass->frame_info_length : 48;
    if (pass->uniforms && pass->uniform_length >= 48) {
        memset(pass->uniforms, 0, 48);
        if (length > 0) memcpy(pass->uniforms, pass->frame_info, length);
        // FlowFrameInfo.frame, after the float4 size and float2 textureOffset.
        uint32_t frame;
        memcpy(&frame, (const uint8_t *)pass->uniforms + 24, sizeof(frame));
        store(COUNTER_PROBE_FRAME, frame);
    }
}

static FlowMTLResidencySet probe_residency_set(void *ctx) {
    (void)ctx;
    return probe_residency;
}

static const FlowMetal4Node probe_metal4 = {sizeof(FlowMetal4Node), probe_prepare, probe_encode, probe_residency_set};

static const FlowDisplayNode probe_node = {
    sizeof(FlowDisplayNode),
    NULL,
    FLOW_STR(FLOW_RUNTIME_METAL4),
    FLOW_STR("{\"hook\": \"scaled\", \"readsInput\": false, \"colorSpace\": \"linearRGB\", \"qualityLevels\": 2, "
             "\"properties\": [\"com.example.strength\"], \"bindings\": [\"MAIN\", \"NATIVE\"], "
             "\"savedTexture\": \"PROBE\", \"x-unknown\": 1}"),
    probe_configure,
    probe_set_quality,
    &probe_metal4,
    probe_destroy,
};

// MARK: broken

static int32_t broken_configure(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures,
                                FlowError *error) {
    (void)ctx;
    (void)context;
    (void)error;
    copy_spec(input, textures);
    return FLOW_OK;
}

static int32_t broken_prepare(void *ctx, FlowMTLDevice device, FlowError *error) {
    (void)ctx;
    (void)device;
    count(COUNTER_BROKEN_PREPARE);
    return fail(error, "broken on purpose");
}

static void broken_encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
    (void)ctx;
    (void)encoder;
    (void)pass;
}

static const FlowMetal4Node broken_metal4 = {sizeof(FlowMetal4Node), broken_prepare, broken_encode, NULL};

static const FlowDisplayNode broken_node = {
    sizeof(FlowDisplayNode), NULL, FLOW_STR(FLOW_RUNTIME_METAL4), FLOW_STR("{\"hook\": \"main\"}"),
    broken_configure,        NULL, &broken_metal4,               node_destroy,
};

// MARK: sampler

static id<MTLDevice> sampler_device;
static id<MTLLibrary> sampler_library;

static int32_t sampler_prepare(void *ctx, FlowMTLDevice device, FlowMetal4SamplerFunction *function, FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_SAMPLER_PREPARE);
    os_unfair_lock_lock(&lock);
    int32_t result = FLOW_OK;
    if (!sampler_library) {
        @autoreleasepool {
            sampler_library = [device newLibraryWithURL:[NSURL fileURLWithPath:@(library_path)] error:nil];
        }
        sampler_device = device;
        if (!sampler_library) result = fail(error, "cannot load Invert.metallib");
    } else if (sampler_device.registryID != device.registryID) {
        result = fail(error, "made for another device");
    }
    os_unfair_lock_unlock(&lock);
    // Kept until the module is unloaded, past every node's destroy.
    function->library = sampler_library;
#ifdef TEST_SAMPLER_NO_FUNCTION
    function->name = FLOW_STR("flow_no_such_sample");
#else
    function->name = FLOW_STR("flow_invert_sample");
#endif
    return result;
}

/// White, which flow_invert_sample subtracts from.
static void sampler_encode(void *ctx, void *uniforms, uint32_t uniform_length, double headroom, void *state) {
    (void)ctx;
    (void)headroom;
    (void)state;
    synthetic_check_alive();
    count(COUNTER_SAMPLER_ENCODE);
    static const float white[4] = {1, 1, 1, 1};
    if (uniform_length >= sizeof white) memcpy(uniforms, white, sizeof white);
}

static const FlowMetal4Sampler sampler_metal4 = {sizeof(FlowMetal4Sampler), sampler_prepare, sampler_encode, NULL};

static const FlowDisplayNode sampler_node = {
    sizeof(FlowDisplayNode),
    NULL,
    FLOW_STR(FLOW_RUNTIME_METAL4),
    FLOW_STR("{\"hook\": \"scaled\", \"isSampler\": true}"),
    invert_configure,
    NULL,
    &sampler_metal4,
    node_destroy,
};

// MARK: inversion

#ifndef TEST_INVERT_ONLY

/// `passes` of an entry's arguments; 0 if missing.
static int64_t inversion_passes(FlowStr arguments) {
    @autoreleasepool {
        id passes = json_value(arguments, @"passes");
        return [passes isKindOfClass:[NSNumber class]] ? [passes longLongValue] : 0;
    }
}

static int32_t inversion_make(void *ctx, FlowStr arguments, const FlowNodeSink *sink, FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_INVERSION_MAKE);
    int64_t passes = inversion_passes(arguments);
    store(COUNTER_INVERSION_PASSES, passes);
    const FlowDisplayNode *node = &invert_node;
#if defined(TEST_LABEL_B_BREAKS) || defined(TEST_LABEL_B_FAILS)
    @autoreleasepool {
        if ([json_value(arguments, @"label") isEqual:@"b"]) {
#ifdef TEST_LABEL_B_FAILS
            return fail(error, "no b on purpose");
#endif
            node = &broken_node;
        }
    }
#endif
#ifdef TEST_LABEL_CHECKED
    FlowDisplayNode labelled = invert_node;
    @autoreleasepool {
        labelled.ctx = [json_value(arguments, @"label") isEqual:@"b"] ? "b" : "a";
    }
    node = &labelled;
#endif
    for (int64_t index = 0; index < passes; index++) {
        int32_t result = sink->add_display_node(sink->ctx, FLOW_STR("com.example.synthetic.inversion"), node, error);
        if (result != FLOW_OK) {
            node->destroy(node->ctx);
            return result;
        }
    }
    return FLOW_OK;
}

static uint8_t inversion_update(void *ctx, void *const *nodes, uint32_t node_count, FlowStr arguments) {
    (void)ctx;
    (void)nodes;
    synthetic_check_alive();
    count(COUNTER_INVERSION_UPDATE);
    return node_count == inversion_passes(arguments);
}

static void inversion_destroy(void *ctx) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_INVERSION_DESTROY);
}

static const FlowNodeType inversion_type = {
    sizeof(FlowNodeType),
    NULL,
    FLOW_STR("Inversion"),
    FLOW_NODE_GRAPH_DISPLAY,
    FLOW_STR("[{\"name\": \"passes\", \"title\": \"Passes\", \"kind\": \"integer\", \"minimum\": 1, \"maximum\": 3, "
             "\"default\": 1}, {\"name\": \"label\", \"title\": \"Label\", \"kind\": \"choice\", \"choices\": [\"a\", \"b\"], "
             "\"default\": \"a\"}]"),
    inversion_make,
    inversion_update,
    inversion_destroy,
};

// MARK: frame-inversion

/// Its output is its input's spec, as Flow fills `output`.
static int32_t frame_invert_prepare(void *ctx, const FlowStreamSpec *input, FlowMTLDevice device, FlowStreamSpec *output,
                                    FlowError *error) {
    (void)ctx;
    (void)input;
    (void)output;
    synthetic_check_alive();
    count(COUNTER_FRAME_INVERT_PREPARE);
#ifdef TEST_FRAME_INVERT_FAILS
    (void)device;
    return fail(error, "frame-invert fails on purpose");
#else
    return prepare_invert(device, error);
#endif
}

/// flow_invert on each plane; planes are independent, so no dispatch waits for another.
static void frame_invert_encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4FramePass *pass) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_FRAME_INVERT_ENCODE);
    NSUInteger width = invert_state.threadExecutionWidth;
    NSUInteger height = invert_state.maxTotalThreadsPerThreadgroup / width / 2;
    for (uint32_t plane = 0; plane < pass->output_count && plane < pass->input_count; plane++) {
        [frame_invert_table setTexture:pass->input[plane].gpuResourceID atIndex:0];
        [frame_invert_table setTexture:pass->output[plane].gpuResourceID atIndex:1];
        [encoder setComputePipelineState:invert_state];
        [encoder setArgumentTable:frame_invert_table];
        [encoder dispatchThreads:MTLSizeMake(pass->output[plane].width, pass->output[plane].height, 1)
            threadsPerThreadgroup:MTLSizeMake(width, height > 0 ? height : 1, 1)];
    }
}

static const uint32_t frame_invert_formats[] = {FLOW_PIXEL_FORMAT_NV12, FLOW_PIXEL_FORMAT_P010};

static const FlowMetal4FilterNode frame_invert_metal4 = {
    sizeof(FlowMetal4FilterNode), frame_invert_formats, 2, frame_invert_prepare, frame_invert_encode, NULL, 0, 0, 0,
};

static const FlowFrameNode frame_invert_node = {
    sizeof(FlowFrameNode), NULL, FLOW_STR(FLOW_RUNTIME_METAL4), &frame_invert_metal4, node_destroy,
};

static int32_t frame_inversion_make(void *ctx, FlowStr arguments, const FlowNodeSink *sink, FlowError *error) {
    (void)ctx;
    (void)arguments;
    synthetic_check_alive();
    count(COUNTER_FRAME_INVERSION_MAKE);
    int32_t result = sink->add_frame_node(sink->ctx, FLOW_STR("com.example.synthetic.frame-invert"), &frame_invert_node, error);
    if (result != FLOW_OK) frame_invert_node.destroy(frame_invert_node.ctx);
    return result;
}

static void frame_inversion_destroy(void *ctx) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_FRAME_INVERSION_DESTROY);
}

static const FlowNodeType frame_inversion_type = {
    sizeof(FlowNodeType), NULL, FLOW_STR("Frame Inversion"), FLOW_NODE_GRAPH_FRAME, FLOW_STR(""), frame_inversion_make,
    NULL,                 frame_inversion_destroy,
};

// MARK: frame-blend

static id<MTLDevice> frame_blend_device;
static id<MTLComputePipelineState> frame_blend_state;
static id<MTL4ArgumentTable> frame_blend_table;
/// flow_blend's position, which encode writes: the GPU has finished the frame before.
static id<MTLBuffer> frame_blend_position;
static id<MTLResidencySet> frame_blend_residency;

static int32_t make_frame_blend(id<MTLDevice> device, FlowError *error) {
    @autoreleasepool {
        id<MTLLibrary> library = [device newLibraryWithURL:[NSURL fileURLWithPath:@(library_path)] error:nil];
        id<MTLFunction> function = [library newFunctionWithName:@"flow_blend"];
        id<MTLComputePipelineState> state = function ? [device newComputePipelineStateWithFunction:function error:nil] : nil;
        MTL4ArgumentTableDescriptor *descriptor = [[MTL4ArgumentTableDescriptor alloc] init];
        descriptor.maxTextureBindCount = 3;
        descriptor.maxBufferBindCount = 1;
        id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:descriptor error:nil];
        id<MTLBuffer> position = [device newBufferWithLength:sizeof(float) options:MTLResourceStorageModeShared];
        id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:[[MTLResidencySetDescriptor alloc] init]
                                                                        error:nil];
        if (!state || !table || !position || !residency) return fail(error, "cannot make flow_blend");
        [table setAddress:position.gpuAddress atIndex:0];
        [residency addAllocation:position];
        [residency commit];
        frame_blend_device = device;
        frame_blend_state = state;
        frame_blend_table = table;
        frame_blend_position = position;
        frame_blend_residency = residency;
        return FLOW_OK;
    }
}

/// Twice the input's frame rate.
static int32_t frame_blend_prepare(void *ctx, const FlowStreamSpec *input, FlowMTLDevice device, FlowStreamSpec *output,
                                   FlowError *error) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_FRAME_BLEND_PREPARE);
    if (input->frame_rate_numerator <= 0 || input->frame_rate_denominator <= 0) return fail(error, "unknown frame rate");
    os_unfair_lock_lock(&lock);
    int32_t result = FLOW_OK;
    if (!frame_blend_state) {
        result = make_frame_blend(device, error);
    } else if (frame_blend_device.registryID != device.registryID) {
        result = fail(error, "made for another device");
    }
    os_unfair_lock_unlock(&lock);
    if (result == FLOW_OK) output->frame_rate_numerator = input->frame_rate_numerator * 2;
    return result;
}

/// flow_blend of the current frame and the next on each plane.
static void frame_blend_encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4FramePass *pass) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_FRAME_BLEND_ENCODE);
#ifdef TEST_FRAME_BLEND_TRAPS
    abort();
#endif
    store(COUNTER_FRAME_BLEND_WINDOW, pass->window_count);
    store(COUNTER_FRAME_BLEND_POSITION, llround(pass->position * 1000));
    if (pass->window_count != 2) return;
    const FlowMetal4WindowFrame *current = pass->window[0], *next = pass->window[1];
    store(COUNTER_FRAME_BLEND_INDEX_STEP, (int64_t)(next->index - current->index));
    *(float *)frame_blend_position.contents = (float)pass->position;
    NSUInteger width = frame_blend_state.threadExecutionWidth;
    NSUInteger height = frame_blend_state.maxTotalThreadsPerThreadgroup / width / 2;
    for (uint32_t plane = 0; plane < pass->output_count; plane++) {
        [frame_blend_table setTexture:current->planes[plane].gpuResourceID atIndex:0];
        [frame_blend_table setTexture:next->planes[plane].gpuResourceID atIndex:1];
        [frame_blend_table setTexture:pass->output[plane].gpuResourceID atIndex:2];
        [encoder setComputePipelineState:frame_blend_state];
        [encoder setArgumentTable:frame_blend_table];
        [encoder dispatchThreads:MTLSizeMake(pass->output[plane].width, pass->output[plane].height, 1)
            threadsPerThreadgroup:MTLSizeMake(width, height > 0 ? height : 1, 1)];
    }
}

static FlowMTLResidencySet frame_blend_residency_set(void *ctx) {
    (void)ctx;
    return frame_blend_residency;
}

static const FlowMetal4FilterNode frame_blend_metal4 = {
    .size = sizeof(FlowMetal4FilterNode),
    .pixel_formats = frame_invert_formats,
    .pixel_format_count = 2,
    .prepare = frame_blend_prepare,
    .encode = frame_blend_encode,
    .residency_set = frame_blend_residency_set,
    .frames_after = 1,
    .passes_input_frames = 1,
};

static const FlowFrameNode frame_blend_node = {
    sizeof(FlowFrameNode), NULL, FLOW_STR(FLOW_RUNTIME_METAL4), &frame_blend_metal4, node_destroy,
};

/// Adds the node also to a Flow without FLOW_CAP_FRAME_NODE_WINDOW, which refuses it.
static int32_t frame_blend_make(void *ctx, FlowStr arguments, const FlowNodeSink *sink, FlowError *error) {
    (void)ctx;
    (void)arguments;
    synthetic_check_alive();
    count(COUNTER_FRAME_BLEND_MAKE);
    int32_t result = sink->add_frame_node(sink->ctx, FLOW_STR("com.example.synthetic.frame-blend"), &frame_blend_node, error);
    if (result != FLOW_OK) frame_blend_node.destroy(frame_blend_node.ctx);
    return result;
}

static void frame_blend_destroy(void *ctx) {
    (void)ctx;
    synthetic_check_alive();
    count(COUNTER_FRAME_BLEND_DESTROY);
}

static const FlowNodeType frame_blend_type = {
    sizeof(FlowNodeType), NULL, FLOW_STR("Frame Blend"), FLOW_NODE_GRAPH_FRAME, FLOW_STR(""), frame_blend_make,
    NULL,                 frame_blend_destroy,
};
#endif

// MARK: Registration

static const FlowDisplayNode unknown_runtime_node = {
    sizeof(FlowDisplayNode), NULL, FLOW_STR("x-example"), FLOW_STR("{\"hook\": \"main\"}"),
    broken_configure,        NULL, &broken_metal4,        node_destroy,
};

static const FlowDisplayNode bad_descriptor_node = {
    sizeof(FlowDisplayNode), NULL, FLOW_STR(FLOW_RUNTIME_METAL4), FLOW_STR("{\"hook\": \"nowhere\"}"),
    broken_configure,        NULL, &broken_metal4,               node_destroy,
};

static const FlowComponentRegistry *saved_registry;

/// The result; a node of SPEC.md Flow refused keeps its message and is destroyed, as the module lets go of it.
static int32_t register_node(const char *id, const FlowDisplayNode *node, int specified) {
    FlowComponentInfo info = {sizeof(FlowComponentInfo), {id, strlen(id)}, NULL, 0};
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    int32_t result = saved_registry->register_display_node(saved_registry->ctx, &info, node, &error);
    if (result != FLOW_OK && specified) {
        synthetic_registration_failed(error.message);
        node->destroy(node->ctx);
    }
    host->error_clear(host->ctx, &error);
    return result;
}

void synthetic_register_nodes(const FlowHost *flow, const FlowComponentRegistry *registry) {
    host = flow;
    saved_registry = registry;
    FlowStr path = {NULL, 0};
    FlowError error = {sizeof(FlowError), {NULL, 0}};
    const char *name = "/Invert.metallib";
    if (host->resources_directory(host->ctx, &path, &error) == FLOW_OK &&
        path.length + strlen(name) < sizeof(library_path)) {
        memcpy(library_path, path.data, path.length);
        strcpy(library_path + path.length, name);
    }
    host->error_clear(host->ctx, &error);
#ifdef TEST_SAMPLER_ONLY
    store(COUNTER_REGISTER_SAMPLER, register_node("com.example.synthetic.sampler", &sampler_node, 1));
    return;
#endif
#ifndef TEST_INVERT_ONLY
    // A registry of a Flow before register_node_type ends before it.
    if (registry->size >= offsetof(FlowComponentRegistry, register_node_type) + sizeof(registry->register_node_type)) {
        FlowComponentInfo info = {sizeof(FlowComponentInfo), FLOW_STR("com.example.synthetic.inversion"), NULL, 0};
        int32_t result = registry->register_node_type(registry->ctx, &info, &inversion_type, &error);
        store(COUNTER_REGISTER_INVERSION, result);
        if (result != FLOW_OK) {
            synthetic_registration_failed(error.message);
            inversion_destroy(NULL);
        }
        host->error_clear(host->ctx, &error);
        info.id = FLOW_STR("com.example.synthetic.frame-inversion");
        result = registry->register_node_type(registry->ctx, &info, &frame_inversion_type, &error);
        store(COUNTER_REGISTER_FRAME_INVERSION, result);
        if (result != FLOW_OK) {
            synthetic_registration_failed(error.message);
            frame_inversion_destroy(NULL);
        }
        host->error_clear(host->ctx, &error);
        info.id = FLOW_STR("com.example.synthetic.frame-blend");
        result = registry->register_node_type(registry->ctx, &info, &frame_blend_type, &error);
        store(COUNTER_REGISTER_FRAME_BLEND, result);
        if (result != FLOW_OK) {
            synthetic_registration_failed(error.message);
            frame_blend_destroy(NULL);
        }
        host->error_clear(host->ctx, &error);
    }
#endif
    store(COUNTER_REGISTER_INVERT, register_node("com.example.synthetic.invert", &invert_node, 1));
#ifdef TEST_INVERT_ONLY
    return;
#endif
#ifndef TEST_NO_PROBE
    store(COUNTER_REGISTER_PROBE, register_node("com.example.synthetic.probe", &probe_node, 1));
#endif
#ifndef TEST_NO_SAMPLER
    store(COUNTER_REGISTER_SAMPLER, register_node("com.example.synthetic.sampler", &sampler_node, 1));
#endif
#ifdef TEST_NO_BROKEN
    (void)broken_node;
#else
    store(COUNTER_REGISTER_BROKEN, register_node("com.example.synthetic.broken", &broken_node, 1));
#endif
    store(COUNTER_REGISTER_UNKNOWN_RUNTIME,
          register_node("com.example.synthetic.unknown-runtime", &unknown_runtime_node, 0));
    store(COUNTER_REGISTER_BAD_DESCRIPTOR, register_node("com.example.synthetic.bad-descriptor", &bad_descriptor_node, 0));
}

/// Registers another probe through the registry of the last activation, as a module that kept it would; the result.
__attribute__((visibility("default"))) int32_t flow_test_register_node_again(void) {
    return register_node("com.example.synthetic.late", &probe_node, 0);
}
