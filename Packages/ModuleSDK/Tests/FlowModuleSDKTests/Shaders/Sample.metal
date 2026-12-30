// SampleModule's `invert` kernel and `sampler` function, as FlowMetal's Invert.metal and the test modules'
// InvertSample.metal, compiled by FlowMetalLibrary as authors do (docs/module-sdk.md#display-graph-nodes).
#include <metal_stdlib>

#include "Flow/FlowShader.h"

using namespace metal;

static_assert(sizeof(flow::FlowFrameInfo) == 48, "Metal4NodePass.frameInfoLength");

// 1 − R'G'B' of the input sampled at each output pixel's normalized center, alpha kept.
[[kernel]] void flow_invert(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                            uint2 pixel [[thread_position_in_grid]]) {
    const uint2 size = uint2(output.get_width(), output.get_height());
    if (any(pixel >= size)) {
        return;
    }
    constexpr sampler nearest(coord::normalized, filter::nearest, address::clamp_to_edge);
    const float4 color = input.sample(nearest, (float2(pixel) + 0.5f) / float2(size), level(0));
    output.write(float4(1.0f - color.rgb, color.a), pixel);
}

// The same as a sampler: `uniforms` hold the white to subtract from, which the node writes each frame.
[[visible]] float4 flow_invert_sample(texture2d<float> input, float2 position, float2 scale, constant void *uniforms) {
    constexpr sampler nearest(coord::normalized, filter::nearest, address::clamp_to_edge);
    const float4 color = input.sample(nearest, position, level(0));
    return float4(static_cast<constant float4 *>(uniforms)->rgb - color.rgb, color.a);
}

FLOW_SAMPLER(flow_invert_sample);

// SampleModule's `frame-blend`, as FlowMetal's Blend.metal: one plane of two frames, mixed.
[[kernel]] void flow_blend(texture2d<float> current [[texture(0)]], texture2d<float> next [[texture(1)]],
                           texture2d<float, access::write> output [[texture(2)]], constant float &position [[buffer(0)]],
                           uint2 pixel [[thread_position_in_grid]]) {
    const uint2 size = uint2(output.get_width(), output.get_height());
    if (any(pixel >= size)) {
        return;
    }
    output.write(mix(current.read(pixel), next.read(pixel), position), pixel);
}
