// `ScalerNode`: convolution scalers at the `scale` hook (docs/architecture/modules.md#effects).
#include <metal_stdlib>

#include "Effects.h"
#include "Flow/FlowShader.h"

using namespace metal;

constant int filterKind [[function_constant(EFFECTS_FC_FILTER)]];

namespace {

/// Mitchell–Netravali cubic with parameters b, c.
float cubic(float x, float b, float c) {
    if (x < 1.0f) {
        return ((12.0f - 9.0f * b - 6.0f * c) * x * x * x + (-18.0f + 12.0f * b + 6.0f * c) * x * x + (6.0f - 2.0f * b)) / 6.0f;
    }
    if (x < 2.0f) {
        return ((-b - 6.0f * c) * x * x * x + (6.0f * b + 30.0f * c) * x * x + (-12.0f * b - 48.0f * c) * x + (8.0f * b + 24.0f * c)) /
               6.0f;
    }
    return 0.0f;
}

/// sinc(x)·sinc(x/3) for 0 ≤ x < 3, with one sine: sin(3a) = sin(a)·(3 − 4 sin²(a)), a = πx/3.
float lanczos(float x) {
    if (x < 1e-4f) {
        return 1.0f;
    }
    const float a = M_PI_F / 3.0f * x;
    const float s = sin(a);
    const float s2 = s * s;
    return s2 * (3.0f - 4.0f * s2) / (3.0f * a * a);
}

/// Spline with 6 taps (Helmut Dersch's Panorama Tools fit).
float spline36(float x) {
    if (x < 1.0f) {
        return ((13.0f / 11.0f * x - 453.0f / 209.0f) * x - 3.0f / 209.0f) * x + 1.0f;
    }
    if (x < 2.0f) {
        x -= 1.0f;
        return ((-6.0f / 11.0f * x + 270.0f / 209.0f) * x - 156.0f / 209.0f) * x;
    }
    if (x < 3.0f) {
        x -= 2.0f;
        return ((1.0f / 11.0f * x - 45.0f / 209.0f) * x + 26.0f / 209.0f) * x;
    }
    return 0.0f;
}

/// Weight at distance x ≥ 0 in input texels, scaled for downscaling, of a separable filter.
float weight(float x, constant effects::ScaleUniforms &uniforms) {
    switch (filterKind) {
    case EFFECTS_FILTER_CUBIC:
        return cubic(x, uniforms.filter.y, uniforms.filter.z);
    case EFFECTS_FILTER_LANCZOS:
        return x < 3.0f ? lanczos(x) : 0.0f;
    default:
        return spline36(x);
    }
}

/// Weights along one axis, in pairs of adjacent texels: a pair whose weights share a sign is one bilinear fetch at
/// `position` (texel coordinates) weighted `weight`, which hardware filtering splits by its sub-texel offset; a pair of
/// opposite signs is two fetches, at `position` with `weight` and the next texel with `second`.
template <int Pairs>
struct Taps {
    float position[Pairs];
    float weight[Pairs];
    float second[Pairs];
    float total;
    /// Whether any pair is two fetches.
    bool split;
};

/// Fetches of a pair weighted `w0`, `w1`.
int fetches(float w0, float w1) {
    return w0 * w1 < 0.0f ? 2 : w0 != 0.0f || w1 != 0.0f;
}

/// The taps around `position` (texel space, centers at integers) within `support`, in `pairs` pairs.
template <int Pairs>
Taps<Pairs> taps(float position, float support, float inverseScale, int pairs, constant effects::ScaleUniforms &uniforms) {
    // One texel more than the pairs cover: the pairs start at its first or second texel, whichever takes fewer
    // fetches.
    float w[2 * Pairs + 1];
    const int first = int(floor(position - support));
    Taps<Pairs> taps;
    taps.total = 0.0f;
    for (int i = 0; i <= 2 * pairs; i++) {
        w[i] = weight(abs(float(first + i) - position) * inverseScale, uniforms);
        taps.total += w[i];
    }
    int fetchesEven = 0;
    int fetchesOdd = 0;
    for (int k = 0; k < pairs; k++) {
        fetchesEven += fetches(w[2 * k], w[2 * k + 1]);
        fetchesOdd += fetches(w[2 * k + 1], w[2 * k + 2]);
    }
    const bool odd = fetchesOdd < fetchesEven;
    taps.split = false;
    for (int k = 0; k < pairs; k++) {
        const float w0 = odd ? w[2 * k + 1] : w[2 * k];
        const float w1 = odd ? w[2 * k + 2] : w[2 * k + 1];
        const float center = float(first + 2 * k + odd) + 0.5f;
        const float sum = w0 + w1;
        const bool merged = w0 * w1 >= 0.0f;
        taps.position[k] = merged && sum != 0.0f ? center + w1 / sum : center;
        taps.weight[k] = merged ? sum : w0;
        taps.second[k] = merged ? 0.0f : w1;
        taps.split = taps.split || !merged;
    }
    return taps;
}

/// The weighted sum along `x` of row `y` (texel coordinates).
template <int Pairs>
float4 row(texture2d<float> input, const thread Taps<Pairs> &x, float y, int pairs) {
    constexpr sampler bilinear(coord::pixel, filter::linear, address::clamp_to_edge);
    float4 sum = 0.0f;
    // Fetches in branches wait one by one; unconditional ones overlap.
    for (int k = 0; k < pairs; k++) {
        sum += x.weight[k] * input.sample(bilinear, float2(x.position[k], y), level(0));
    }
    if (x.split) {
        for (int k = 0; k < pairs; k++) {
            sum += x.second[k] * input.sample(bilinear, float2(x.position[k] + 1.0f, y), level(0));
        }
    }
    return sum;
}

/// The separable filters with `Pairs` pairs per axis; `Pairs` is the fallback's maximum, `pairs` the count used.
template <int Pairs>
float4 convolve(texture2d<float> input, float2 position, float2 support, float2 inverseScale, int pairs,
                constant effects::ScaleUniforms &uniforms) {
    const Taps<Pairs> x = taps<Pairs>(position.x, support.x, inverseScale.x, pairs, uniforms);
    const Taps<Pairs> y = taps<Pairs>(position.y, support.y, inverseScale.y, pairs, uniforms);
    float4 sum = 0.0f;
    // When every pixel of the SIMD-group pairs from its first texel, as at integer scales, the last pair is past the
    // support. The two loops keep the column count a constant (a shared helper measured slower).
    if (simd_all(x.weight[pairs - 1] == 0.0f)) {
        for (int j = 0; j < pairs; j++) {
            if (y.weight[j] != 0.0f) {
                sum += y.weight[j] * row(input, x, y.position[j], pairs - 1);
            }
            if (y.second[j] != 0.0f) {
                sum += y.second[j] * row(input, x, y.position[j] + 1.0f, pairs - 1);
            }
        }
        return sum / (x.total * y.total);
    }
    // Rows of weight 0 (past the support, or the second of a merged pair) are skipped.
    for (int j = 0; j < pairs; j++) {
        if (y.weight[j] != 0.0f) {
            sum += y.weight[j] * row(input, x, y.position[j], pairs);
        }
        if (y.second[j] != 0.0f) {
            sum += y.second[j] * row(input, x, y.position[j] + 1.0f, pairs);
        }
    }
    return sum / (x.total * y.total);
}

/// Upscaling and 1:1 with a filter of `Radius`: of the 2·`Radius` taps per axis, the middle two lie in the central lobe,
/// so they are one bilinear fetch; the rest are one each, and every fetch is unconditional.
template <int Radius>
float4 interpolate(texture2d<float> input, float2 position, constant effects::ScaleUniforms &uniforms) {
    constexpr sampler bilinear(coord::pixel, filter::linear, address::clamp_to_edge);
    constexpr int entries = 2 * Radius - 1;
    const float2 base = floor(position);
    const float2 offset = position - base;
    float2 w[2 * Radius];
    float2 total = 0.0f;
    if (filterKind == EFFECTS_FILTER_LANCZOS) {
        // Lanczos' a = πx/3 of taps one texel apart are π/3 apart: sin(a₀ + iπ/3) from one sincos per axis.
        constexpr float cosines[6] = {1.0f, 0.5f, -0.5f, -1.0f, -0.5f, 0.5f};
        constexpr float sines[6] = {0.0f, 0.8660254f, 0.8660254f, 0.0f, -0.8660254f, -0.8660254f};
        const float2 a0 = M_PI_F / 3.0f * (float(1 - Radius) - offset);
        float2 c0;
        const float2 s0 = sincos(a0, c0);
        for (int i = 0; i < 2 * Radius; i++) {
            const float2 a = a0 + M_PI_F / 3.0f * float(i);
            const float2 s = s0 * cosines[i] + c0 * sines[i];
            const float2 s2 = s * s;
            w[i] = select(s2 * (3.0f - 4.0f * s2) / (3.0f * a * a), 1.0f, abs(a) < 1e-4f);
            total += w[i];
        }
    } else {
        for (int i = 0; i < 2 * Radius; i++) {
            const float2 d = abs(float(i - Radius + 1) - offset);
            w[i] = float2(weight(d.x, uniforms), weight(d.y, uniforms));
            total += w[i];
        }
    }
    // Texel coordinates and weights of the fetches.
    float2 at[entries];
    float2 weights[entries];
    for (int i = 0; i < entries; i++) {
        const int tap = i < Radius ? i : i + 1;
        at[i] = base + float(tap - Radius + 1) + 0.5f;
        weights[i] = w[tap];
    }
    const float2 middle = w[Radius - 1] + w[Radius];
    at[Radius - 1] += w[Radius] / middle;
    weights[Radius - 1] = middle;
    float4 sum = 0.0f;
    for (int j = 0; j < entries; j++) {
        float4 row = 0.0f;
        for (int i = 0; i < entries; i++) {
            row += weights[i].x * input.sample(bilinear, float2(at[i].x, at[j].y), level(0));
        }
        sum += weights[j].y * row;
    }
    return sum / (total.x * total.y);
}

/// EWA with `Taps` taps per axis, `taps` of them used: the weight of the distance squared, from `table`, linearly
/// interpolated; taps outside the disk weigh 0, so every fetch is unconditional.
template <int Taps>
float4 radial(texture2d<float> input, float2 position, float2 support, float2 inverseScale, int taps,
              constant effects::ScaleUniforms &uniforms) {
    const float entries = uniforms.table.y;
    const float toIndex = entries / uniforms.table.x;
    constant float *table = uniforms.weights;
    const int2 last = int2(input.get_width(), input.get_height()) - 1;
    const int2 first = int2(floor(position - support)) + 1;
    float dx2[Taps];
    uint columns[Taps];
    for (int i = 0; i < taps; i++) {
        const float dx = (float(first.x + i) - position.x) * inverseScale.x;
        dx2[i] = dx * dx;
        columns[i] = uint(clamp(first.x + i, 0, last.x));
    }
    float4 sum = 0.0f;
    float total = 0.0f;
    for (int j = 0; j < taps; j++) {
        const float dy = (float(first.y + j) - position.y) * inverseScale.y;
        const float dy2 = dy * dy;
        const uint y = uint(clamp(first.y + j, 0, last.y));
        for (int i = 0; i < taps; i++) {
            // Past the radius: the table's last entry, 0.
            const float t = min((dx2[i] + dy2) * toIndex, entries);
            const int index = min(int(t), int(entries) - 1);
            const float w = mix(table[index], table[index + 1], t - float(index));
            sum += w * input.read(uint2(columns[i], y));
            total += w;
        }
    }
    return sum / total;
}

}  // namespace

// The sampler function, once per output pixel: the weighted sum of the input texels within the filter's
// support around `position`, normalized by the weights' sum. Downscaling widens the filter by the scale (antialiasing),
// up to EFFECTS_MAX_TAPS taps per axis.
[[visible]] float4 effects_scale(texture2d<float> input, float2 position, float2 scale, constant void *data) {
    constant effects::ScaleUniforms &uniforms = *static_cast<constant effects::ScaleUniforms *>(data);
    const float2 inputSize = float2(input.get_width(), input.get_height());
    const float radius = uniforms.filter.x;
    const float2 widening = clamp(scale, 1.0f, EFFECTS_MAX_TAPS / (2.0f * radius));
    const float2 support = radius * widening;
    const float2 inverseScale = 1.0f / widening;
    // Texel space, texel centers at integers.
    position = position * inputSize - 0.5f;
    if (filterKind == EFFECTS_FILTER_EWA) {
        // Taps per axis cover the support's span, which is uniform: a compile-time count up to 13.
        const int taps = int(ceil(2.0f * max(support.x, support.y)));
        switch (taps) {
        case 7:
            return radial<7>(input, position, support, inverseScale, 7, uniforms);
        case 8:
            return radial<8>(input, position, support, inverseScale, 8, uniforms);
        case 9:
            return radial<9>(input, position, support, inverseScale, 9, uniforms);
        case 10:
            return radial<10>(input, position, support, inverseScale, 10, uniforms);
        case 11:
            return radial<11>(input, position, support, inverseScale, 11, uniforms);
        case 12:
            return radial<12>(input, position, support, inverseScale, 12, uniforms);
        case 13:
            return radial<13>(input, position, support, inverseScale, 13, uniforms);
        default:
            return radial<EFFECTS_MAX_TAPS>(input, position, support, inverseScale, min(taps, EFFECTS_MAX_TAPS), uniforms);
        }
    }
    if (all(widening == 1.0f)) {
        return filterKind == EFFECTS_FILTER_CUBIC ? interpolate<2>(input, position, uniforms) : interpolate<3>(input, position, uniforms);
    }
    // Pairs cover one texel more than the support's span, which is uniform, so the pairs are a compile-time count
    // (weights in registers) up to 8.
    const int pairs = int(ceil(2.0f * max(support.x, support.y))) / 2 + 1;
    switch (pairs) {
    case 3:
        return convolve<3>(input, position, support, inverseScale, 3, uniforms);
    case 4:
        return convolve<4>(input, position, support, inverseScale, 4, uniforms);
    case 5:
        return convolve<5>(input, position, support, inverseScale, 5, uniforms);
    case 6:
        return convolve<6>(input, position, support, inverseScale, 6, uniforms);
    case 7:
        return convolve<7>(input, position, support, inverseScale, 7, uniforms);
    case 8:
        return convolve<8>(input, position, support, inverseScale, 8, uniforms);
    default:
        return convolve<EFFECTS_MAX_TAPS / 2 + 1>(input, position, support, inverseScale, pairs, uniforms);
    }
}

FLOW_SAMPLER(effects_scale);
