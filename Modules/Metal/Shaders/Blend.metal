// `BlendFilterNode` (benchmarks and tests): one plane of two frames, mixed.
#include <metal_stdlib>

using namespace metal;

[[kernel]] void flow_blend(texture2d<float> current [[texture(0)]], texture2d<float> next [[texture(1)]],
                           texture2d<float, access::write> output [[texture(2)]], constant float &position [[buffer(0)]],
                           uint2 pixel [[thread_position_in_grid]]) {
    output.write(mix(current.read(pixel), next.read(pixel), position), pixel);
}
