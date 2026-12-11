// The test modules' `sampler` (SDK/conformance/SPEC.md), compiled with FlowMetal's Invert.metal into their
// Invert.metallib: 1 − R'G'B' of its input, alpha kept, as a sampler's function. Not including Flow/FlowShader.h, as the
// tests compile this file alone, it declares `flow_sample`'s signature itself.
#include <metal_stdlib>

using namespace metal;

// `uniforms` hold the white to subtract from, which the node writes each frame.
[[visible]] float4 flow_invert_sample(texture2d<float> input, float2 position, float2 scale, constant void *uniforms) {
    constexpr sampler nearest(coord::normalized, filter::nearest, address::clamp_to_edge);
    const float4 color = input.sample(nearest, position, level(0));
    return float4(static_cast<constant float4 *>(uniforms)->rgb - color.rgb, color.a);
}
