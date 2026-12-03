// `InvertNode` (benchmarks and tests): 1 − R'G'B' of its input, alpha kept, as a node pass of its own.
#include <metal_stdlib>

using namespace metal;

// One thread per output pixel; samples the input at the pixel's normalized center, so a drawable of another size while
// the window resizes still reads inside it.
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
