// `SharpenNode`: contrast-adaptive sharpening at the `scaled` hook (docs/architecture/modules.md#effects), the
// algorithm of AMD FidelityFX CAS (MIT): a 5-tap cross whose negative lobe shrinks where the 3×3 neighborhood already
// has contrast, so edges do not ring and flat areas do not gain noise.
#include <metal_stdlib>

#include "Effects.h"
#include "Flow/FlowShader.h"

using namespace metal;

// The sampler function, once per output pixel: the input texel under `position`. The input is the output's size but
// while the window resizes, when the pass writes the drawable.
[[visible]] float4 effects_sharpen(texture2d<float> input, float2 position, float2 scale, constant void *data) {
    constant effects::SharpenUniforms &uniforms = *static_cast<constant effects::SharpenUniforms *>(data);
    // The sampler clamps the taps to the edge for free, where `read` needed nine clamps.
    constexpr sampler nearest(coord::pixel, filter::nearest, address::clamp_to_edge);
    const float2 center = position * float2(input.get_width(), input.get_height());
    auto at = [&](int x, int y) { return input.sample(nearest, center, level(0), int2(x, y)); };
    const float4 e = at(0, 0);
    const float3 b = at(0, -1).rgb, d = at(-1, 0).rgb, f = at(1, 0).rgb, h = at(0, 1).rgb;
    const float3 a = at(-1, -1).rgb, c = at(1, -1).rgb, g = at(-1, 1).rgb, i = at(1, 1).rgb;
    // Soft minimum and maximum: the cross's plus the 3×3's, in [0, 2]; light above SDR white counts as white.
    const float3 crossMin = min(min(min(b, d), min(f, h)), e.rgb);
    const float3 crossMax = max(max(max(b, d), max(f, h)), e.rgb);
    const float3 lo = saturate(crossMin + min(crossMin, min(min(a, c), min(g, i))));
    const float3 hi = clamp(crossMax + max(crossMax, max(max(a, c), max(g, i))), 0.0f, 2.0f);
    // Headroom to black or white over the local maximum, as the lobe's weight.
    const float3 amount = sqrt(saturate(min(lo, 2.0f - hi) / max(hi, 1e-5f)));
    const float3 w = amount * uniforms.peak.x;
    const float3 color = ((b + d + f + h) * w + e.rgb) / (1.0f + 4.0f * w);
    return float4(color, e.a);
}

FLOW_SAMPLER(effects_sharpen);
