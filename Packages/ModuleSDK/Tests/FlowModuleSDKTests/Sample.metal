// SampleModule's kernels, compiled by the tests as authors do (docs/module-sdk.md#display-graph-節點), with this SDK's
// Shaders/Include.
#include <metal_stdlib>

#include "Flow/ShaderABI.h"

using namespace metal;

static_assert(sizeof(flow::FlowFrameInfo) == 48, "Metal4NodePass.frameInfoLength");

// 1 − R'G'B', and FlowFrameInfo.frame as alpha.
[[kernel]] void sample_invert(texture2d<float, access::read> input [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              constant flow::FlowFrameInfo &info [[buffer(0)]], uint2 pixel [[thread_position_in_grid]]) {
    if (any(pixel >= uint2(output.get_width(), output.get_height()))) {
        return;
    }
    output.write(float4(1.0f - input.read(pixel).rgb, float(info.frame)), pixel);
}

// Nearest-neighbor 2× upscale.
[[kernel]] void sample_double(texture2d<float, access::read> input [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              uint2 pixel [[thread_position_in_grid]]) {
    if (any(pixel >= uint2(output.get_width(), output.get_height()))) {
        return;
    }
    output.write(input.read(pixel / 2), pixel);
}

// A copy, the second dispatch of SampleDoubleNode's pass.
[[kernel]] void sample_copy(texture2d<float, access::read> input [[texture(0)]],
                            texture2d<float, access::write> output [[texture(1)]], uint2 pixel [[thread_position_in_grid]]) {
    if (any(pixel >= uint2(output.get_width(), output.get_height()))) {
        return;
    }
    output.write(input.read(pixel), pixel);
}
