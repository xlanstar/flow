// Color conversion helpers (docs/architecture/modules.md#metal). Constant arguments fold away under function constants.
#pragma once

#include <metal_stdlib>

#include "Flow/FlowShader.h"

namespace flow {

/// Luma and chroma weights (Kr, Kb) of a Y'CbCr matrix.
struct LumaWeights {
    float kr;
    float kb;
};

constant LumaWeights bt601Weights = {0.299f, 0.114f};
constant LumaWeights bt709Weights = {0.2126f, 0.0722f};
constant LumaWeights bt2020Weights = {0.2627f, 0.0593f};

/// Normalized unorm samples → Y' in [0, 1] and Cb/Cr in [-0.5, 0.5] (ITU-T H.273 quantization).
/// `codeScale` maps each component to a code value, e.g. 255 for 8-bit, 65535 / 64 for 10-bit in the high bits of 16
/// (P010), 2^bitDepth − 1 for a normalized code value.
inline metal::float3 dequantize(metal::float3 sample, metal::float3 codeScale, int bitDepth, bool fullRange) {
    const float steps = float(1 << (bitDepth - 8));
    const float maxCode = float((1 << bitDepth) - 1);
    const metal::float3 code = sample * codeScale;
    if (fullRange) {
        return metal::float3(code.x / maxCode, (code.yz - steps * 128.0f) / maxCode);
    }
    return metal::float3((code.x - steps * 16.0f) / (steps * 219.0f), (code.yz - steps * 128.0f) / (steps * 224.0f));
}

/// Normalized unorm samples of G, B, R in Y', Cb, Cr (the identity matrix) → each in [0, 1], at luma's range.
inline metal::float3 dequantizeRGB(metal::float3 sample, metal::float3 codeScale, int bitDepth, bool fullRange) {
    const float steps = float(1 << (bitDepth - 8));
    const metal::float3 code = sample * codeScale;
    return fullRange ? code / float((1 << bitDepth) - 1) : (code - steps * 16.0f) / (steps * 219.0f);
}

/// `dequantize` with one `codeScale` for every component.
inline metal::float3 dequantize(metal::float3 sample, float codeScale, int bitDepth, bool fullRange) {
    return dequantize(sample, metal::float3(codeScale), bitDepth, fullRange);
}

/// Non-constant-luminance Y'CbCr → R'G'B'.
inline metal::float3 ycbcrToRGB(metal::float3 ycbcr, LumaWeights weights) {
    const float kr = weights.kr;
    const float kb = weights.kb;
    const float kg = 1.0f - kr - kb;
    const float y = ycbcr.x;
    const float cb = ycbcr.y;
    const float cr = ycbcr.z;
    return metal::float3(
        y + (2.0f - 2.0f * kr) * cr,
        y - (2.0f * kb * (1.0f - kb) / kg) * cb - (2.0f * kr * (1.0f - kr) / kg) * cr,
        y + (2.0f - 2.0f * kb) * cb
    );
}

/// ST 2084 constants.
constant float pqM1 = 0.1593017578125f;
constant float pqM2 = 78.84375f;
constant float pqC1 = 0.8359375f;
constant float pqC2 = 18.8515625f;
constant float pqC3 = 18.6875f;

/// `pqToLinear` before its last power: linear light to the power m1, so a caller can fold a power of its own into it.
template <typename T>
inline T pqToLinearM1(T signal) {
    const T p = metal::powr(metal::saturate(signal), 1.0f / pqM2);
    return metal::max(p - pqC1, 0.0f) / (pqC2 - pqC3 * p);
}

/// `linearToPQ` after its first power: takes linear light to the power m1.
template <typename T>
inline T linearM1ToPQ(T y) {
    return metal::powr((pqC1 + pqC2 * y) / (1.0f + pqC3 * y), pqM2);
}

/// ST 2084 EOTF: PQ signal → linear light, 1 = 10000 cd/m².
template <typename T>
inline T pqToLinear(T signal) {
    return metal::powr(pqToLinearM1(signal), 1.0f / pqM1);
}

/// Inverse of `pqToLinear`.
template <typename T>
inline T linearToPQ(T linear) {
    return linearM1ToPQ(metal::powr(metal::max(linear, 0.0f), pqM1));
}

/// BT.2100 HLG inverse OETF and OOTF for a 1000 cd/m² display (system gamma 1.2): signal → display light, 1 = 10000 cd/m².
inline metal::float3 hlgToLinear(metal::float3 signal) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    const metal::float3 e = metal::saturate(signal);
    const metal::float3 scene = metal::select((metal::exp((e - c) / a) + b) / 12.0f, e * e / 3.0f, e <= 0.5f);
    const float luminance = metal::dot(scene, metal::float3(0.2627f, 0.6780f, 0.0593f));
    return 0.1f * metal::powr(metal::max(luminance, 1e-6f), 0.2f) * scene;
}

/// Inverse of `hlgToLinear`: the inverse OOTF for a 1000 cd/m² display, then the HLG OETF.
inline metal::float3 linearToHLG(metal::float3 display) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    // Display light F = Ys^0.2 · E with luminance Yd = Ys^1.2, so E = F · Yd^(-1/6).
    const metal::float3 f = metal::max(display, 0.0f) * 10.0f;
    const float luminance = metal::dot(f, metal::float3(0.2627f, 0.6780f, 0.0593f));
    const metal::float3 scene = f * metal::powr(metal::max(luminance, 1e-6f), -1.0f / 6.0f);
    return metal::select(a * metal::log(metal::max(12.0f * scene - b, 1e-6f)) + c, metal::sqrt(3.0f * scene), scene <= 1.0f / 12.0f);
}

/// `adjustColor` without its gamma, never negative.
inline metal::float3 adjustColorBeforeGamma(metal::float3 rgb, LumaWeights weights, metal::float4 params) {
    const float luma = metal::dot(rgb, metal::float3(weights.kr, 1.0f - weights.kr - weights.kb, weights.kb));
    rgb = luma + params.x * (rgb - luma);
    rgb = params.y * rgb + params.z;
    // Dequantized black lands about 1e-7 off zero, which a strong gamma (x^(1/8)) would lift to visible gray.
    return metal::select(rgb, 0.0f, rgb < 1e-6f);
}

/// User color adjustment in mpv's order (docs/architecture/rendering.md#built-in-steps): saturation around the matrix's luma,
/// contrast gain, brightness offset, then gamma. `params` as in `DisplayUniforms::adjust`.
inline metal::float3 adjustColor(metal::float3 rgb, LumaWeights weights, metal::float4 params) {
    return metal::powr(adjustColorBeforeGamma(rgb, weights, params), params.w);
}

/// `adjustColor` for PQ or HLG R'G'B': in display light relative to SDR white (203 cd/m², BT.2408) encoded with a 1/2.4
/// power, where adjustments act as on SDR; then back to the source's transfer function.
inline metal::float3 adjustHDRColor(metal::float3 signal, bool hlg, LumaWeights weights, metal::float4 params) {
    const float white = FLOW_SDR_WHITE / 10000.0f;
    if (hlg) {
        const metal::float3 encoded = metal::powr(hlgToLinear(signal) / white, 1.0f / 2.4f);
        const metal::float3 adjusted = adjustColorBeforeGamma(encoded, weights, params);
        return linearToHLG(metal::powr(adjusted, params.w * 2.4f) * white);
    }
    // The 1/2.4 and 2.4 powers, the gamma, and SDR white fold into PQ's m1 powers: 12 powers instead of 21.
    const float whiteRoot = 5.072359f; // white^(-1/2.4) for FLOW_SDR_WHITE
    const float whiteM1 = 0.53750331f; // white^m1 for FLOW_SDR_WHITE
    const metal::float3 encoded = metal::powr(pqToLinearM1(signal), 1.0f / (2.4f * pqM1)) * whiteRoot;
    const metal::float3 adjusted = adjustColorBeforeGamma(encoded, weights, params);
    return linearM1ToPQ(metal::powr(adjusted, params.w * (2.4f * pqM1)) * whiteM1);
}

/// sRGB decoding to linear light.
inline metal::float3 srgbToLinear(metal::float3 encoded) {
    const metal::float3 v = metal::saturate(encoded);
    return metal::select(metal::powr((v + 0.055f) / 1.055f, 2.4f), v / 12.92f, v <= 0.04045f);
}

/// sRGB encoding of linear light in [0, 1].
inline metal::float3 linearToSRGB(metal::float3 linear) {
    const metal::float3 v = metal::saturate(linear);
    return metal::select(1.055f * metal::powr(v, 1.0f / 2.4f) - 0.055f, 12.92f * v, v <= 0.0031308f);
}

/// BT.2390 EETF (knee and Hermite spline in PQ, no black lift) on max(R, G, B), which keeps hue: display light in and
/// out, 1 = SDR white (203 cd/m², BT.2408). `peakSignal` is max(R, G, B) as a PQ signal; `params` as in
/// `DisplayUniforms::toneMap`.
inline metal::float3 toneMap(metal::float3 light, float peakSignal, metal::float4 params) {
    const float white = FLOW_SDR_WHITE / 10000.0f;
    const float peak = metal::max(light.r, metal::max(light.g, light.b)) * white;
    if (peak <= 0.0f) {
        return light;
    }
    // Normalized to the source peak, where the EETF is defined.
    const float e1 = metal::min(peakSignal / params.x, 1.0f);
    if (e1 <= params.z) {
        return light;
    }
    const float t = (e1 - params.z) / (1.0f - params.z);
    const float t2 = t * t;
    const float t3 = t2 * t;
    const float e2 = (2.0f * t3 - 3.0f * t2 + 1.0f) * params.z + (t3 - 2.0f * t2 + t) * (1.0f - params.z) + (-2.0f * t3 + 3.0f * t2) * params.y;
    return light * (pqToLinear(e2 * params.x) / peak);
}

/// `toneMap` that finds the peak signal itself.
inline metal::float3 toneMap(metal::float3 light, metal::float4 params) {
    const float white = FLOW_SDR_WHITE / 10000.0f;
    return toneMap(light, linearToPQ(metal::max(light.r, metal::max(light.g, light.b)) * white), params);
}

/// Display light, 1 = SDR white, in the source's primaries → the output: `toOutput` rows convert the primaries, then
/// the sRGB curve (`FLOW_TRANSFER_SDR`) or extended range as it is (`FLOW_TRANSFER_LINEAR`).
inline metal::float3 encode(metal::float3 light, int transfer, metal::float4 toOutputR, metal::float4 toOutputG,
                            metal::float4 toOutputB) {
    const metal::float3 rgb = metal::float3(metal::dot(toOutputR.xyz, light), metal::dot(toOutputG.xyz, light),
                                            metal::dot(toOutputB.xyz, light));
    return transfer == FLOW_TRANSFER_SDR ? linearToSRGB(rgb) : rgb;
}

/// Source R'G'B' → display light, 1 = SDR white (203 cd/m², BT.2408): SDR as BT.1886 with zero black, PQ and HLG as
/// `pqToLinear` and `hlgToLinear`. `transfer` is a FLOW_TRANSFER_* other than none.
inline metal::float3 linearize(metal::float3 rgb, int transfer) {
    const float white = FLOW_SDR_WHITE / 10000.0f;
    if (transfer == FLOW_TRANSFER_PQ) {
        return metal::float3(pqToLinear(rgb.r), pqToLinear(rgb.g), pqToLinear(rgb.b)) / white;
    }
    if (transfer == FLOW_TRANSFER_HLG) {
        return hlgToLinear(rgb) / white;
    }
    return metal::powr(metal::max(rgb, 0.0f), 2.4f);
}

/// Inverse of `linearize`; negative light (a scaler's undershoot) is black.
inline metal::float3 delinearize(metal::float3 light, int transfer) {
    const float white = FLOW_SDR_WHITE / 10000.0f;
    const metal::float3 linear = metal::max(light, 0.0f);
    if (transfer == FLOW_TRANSFER_PQ) {
        const metal::float3 display = linear * white;
        return metal::float3(linearToPQ(display.r), linearToPQ(display.g), linearToPQ(display.b));
    }
    if (transfer == FLOW_TRANSFER_HLG) {
        return linearToHLG(linear * white);
    }
    return metal::powr(linear, 1.0f / 2.4f);
}

/// mpv's sigmoidal contrast over linear light clamped to [0, 1]; `params` as in `DisplayUniforms::sigmoid`.
inline metal::float3 sigmoidize(metal::float3 linear, metal::float4 params) {
    const metal::float3 x = metal::saturate(linear);
    return params.x - metal::log(1.0f / (x * params.w + params.z) - 1.0f) / params.y;
}

/// Inverse of `sigmoidize`.
inline metal::float3 unsigmoidize(metal::float3 sigmoid, metal::float4 params) {
    return (1.0f / (1.0f + metal::exp(params.y * (params.x - sigmoid))) - params.z) / params.w;
}

/// Ordered dither: adds an 8×8 Bayer threshold, under one step of `bitDepth` bits, so rounding into the drawable
/// does not band gradients.
inline metal::float3 orderedDither(metal::float3 rgb, metal::uint2 pixel, int bitDepth) {
    const metal::uint x = pixel.x & 7u;
    const metal::uint v = x ^ (pixel.y & 7u);
    // Bits of v and x interleaved and reversed: the recursive Bayer matrix's index.
    const metal::uint index = ((v & 1u) << 5) | ((x & 1u) << 4) | ((v & 2u) << 2) | ((x & 2u) << 1) | ((v & 4u) >> 1)
        | ((x & 4u) >> 2);
    const float threshold = (float(index) + 0.5f) / 64.0f - 0.5f;
    return rgb + threshold / float((1 << bitDepth) - 1);
}

} // namespace flow
