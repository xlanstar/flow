// Built-in display pass (docs/architecture/rendering.md#shader): the fields of a `FusedPass` in their order, so any
// pass FlowGraph fuses runs here. Bilinear chroma upsampling → Y'CbCr→R'G'B' → color adjustment (if any), or a texture
// or sampler node fetching an earlier pass's output; at output coordinates with `scale` → (un)linearization and
// (un)sigmoidization around a scale node (if any) → the graph's tone mapping and encoding for the output (if it tone
// maps) → overlay blending (if drawn) → ordered dither (if the drawable has less precision).
#include <metal_stdlib>

#include "Flow/Color.h"
#include "Flow/FlowShader.h"

using namespace metal;

constant int flowMatrix [[function_constant(FLOW_FC_MATRIX)]];
constant bool flowFullRange [[function_constant(FLOW_FC_FULL_RANGE)]];
constant int flowBitDepth [[function_constant(FLOW_FC_BIT_DEPTH)]];
constant bool flowToneMap [[function_constant(FLOW_FC_TONE_MAP)]];
constant int flowAdjust [[function_constant(FLOW_FC_ADJUST)]];
constant int flowOverlay [[function_constant(FLOW_FC_OVERLAY)]];
constant int flowPlanes [[function_constant(FLOW_FC_PLANES)]];
constant int flowInput [[function_constant(FLOW_FC_INPUT)]];
constant bool flowWritesOutput [[function_constant(FLOW_FC_WRITES_OUTPUT)]];
constant int flowLinearize [[function_constant(FLOW_FC_LINEARIZE)]];
constant bool flowSigmoidize [[function_constant(FLOW_FC_SIGMOIDIZE)]];
constant bool flowUnsigmoidize [[function_constant(FLOW_FC_UNSIGMOIDIZE)]];
constant int flowDelinearize [[function_constant(FLOW_FC_DELINEARIZE)]];
constant int flowEncode [[function_constant(FLOW_FC_ENCODE)]];
constant int flowDither [[function_constant(FLOW_FC_DITHER)]];
constant bool flowSamples [[function_constant(FLOW_FC_SAMPLER)]];
constant bool flowClampsUnderOverlay [[function_constant(FLOW_FC_CLAMPS_UNDER_OVERLAY)]];
constant int flowPlaneTextures [[function_constant(FLOW_FC_PLANE_TEXTURES)]];
constant int flowMerge [[function_constant(FLOW_FC_MERGE)]];
constant bool flowHasOverlay = flowOverlay != FLOW_TRANSFER_NONE;
constant bool flowReadsRGB = flowInput == FLOW_INPUT_RGB;
constant bool flowReadsNative = flowInput == FLOW_INPUT_NATIVE;
constant bool flowLumaTexture = (flowPlaneTextures & FLOW_PLANE_TEXTURE_LUMA) != 0;
constant bool flowChromaTexture = (flowPlaneTextures & FLOW_PLANE_TEXTURE_CHROMA) != 0;
// A chroma texture holds Cb and Cr as a two-plane frame's plane 1 does.
constant int flowSampledPlanes = flowChromaTexture ? FLOW_PLANES_BIPLANAR : flowPlanes;
constant bool flowReadsPlanes = flowInput == FLOW_INPUT_PLANES;
constant bool flowHasChroma = flowReadsPlanes && flowSampledPlanes != FLOW_PLANES_LUMA;
constant bool flowHasPlane2 = flowReadsPlanes && flowSampledPlanes == FLOW_PLANES_TRIPLANAR;

/// Normalized Y'CbCr samples at luma coordinate `lumaCoord` and chroma coordinate `chromaCoord`, per FLOW_FC_PLANES;
/// luma alone leaves chroma for `videoColor` to neutralize.
static float3 sampleSource(texture2d<float> plane0, texture2d<float> plane1, texture2d<float> plane2, float2 lumaCoord,
                           float2 chromaCoord) {
    constexpr sampler bilinear(coord::normalized, filter::linear, address::clamp_to_edge);
    // A merge of chroma alone reads no luma.
    const float luma = flowMerge == FLOW_MERGE_CHROMA ? 0.0f : plane0.sample(bilinear, lumaCoord, level(0)).r;
    switch (flowSampledPlanes) {
    case FLOW_PLANES_LUMA:
        return float3(luma, 0.0f, 0.0f);
    case FLOW_PLANES_TRIPLANAR:
        return float3(luma, plane1.sample(bilinear, chromaCoord, level(0)).r, plane2.sample(bilinear, chromaCoord, level(0)).r);
    case FLOW_PLANES_BIPLANAR:
    default:
        return float3(luma, plane1.sample(bilinear, chromaCoord, level(0)).rg);
    }
}

/// The steps after the pass's fetch and conversion, in `FusedPass` order. Tone mapping and encoding follow linear light.
static float3 lightAndToneMap(float3 rgb, constant flow::DisplayUniforms& uniforms) {
    // PQ is monotonic, so the peak's PQ signal is the brightest channel's: tone mapping skips a linearToPQ.
    const bool knowsPeakSignal = flowLinearize == FLOW_TRANSFER_PQ && !flowSigmoidize && !flowUnsigmoidize;
    const float peakSignal = saturate(max(rgb.r, max(rgb.g, rgb.b)));
    if (flowLinearize != FLOW_TRANSFER_NONE) {
        rgb = flow::linearize(rgb, flowLinearize);
    }
    if (flowSigmoidize) {
        rgb = flow::sigmoidize(rgb, uniforms.sigmoid);
    }
    if (flowUnsigmoidize) {
        rgb = flow::unsigmoidize(rgb, uniforms.sigmoid);
    }
    if (flowDelinearize != FLOW_TRANSFER_NONE) {
        rgb = flow::delinearize(rgb, flowDelinearize);
    }
    if (flowToneMap) {
        rgb = knowsPeakSignal ? flow::toneMap(rgb, peakSignal, uniforms.toneMap) : flow::toneMap(rgb, uniforms.toneMap);
    }
    if (flowEncode != FLOW_TRANSFER_NONE) {
        rgb = flow::encode(rgb, flowEncode, uniforms.toOutputR, uniforms.toOutputG, uniforms.toOutputB);
    }
    return rgb;
}

/// The source at destination coordinates `uv`, through every step before the overlay.
static float3 videoColor(texture2d<float> plane0, texture2d<float> plane1, texture2d<float> plane2,
                         constant flow::DisplayUniforms& uniforms, constant uchar *samplerUniforms, float2 uv) {
    const float3 p = float3(uv, 1.0f);
    const float2 lumaCoord = float2(dot(uniforms.lumaX.xyz, p), dot(uniforms.lumaY.xyz, p));
    if (flowReadsRGB && flowSamples) {
        return lightAndToneMap(flow_sample(plane0, lumaCoord, uniforms.sample.zw, samplerUniforms).rgb, uniforms);
    }
    if (flowReadsRGB) {
        constexpr sampler bilinear(coord::normalized, filter::linear, address::clamp_to_edge);
        return lightAndToneMap(plane0.sample(bilinear, lumaCoord, level(0)).rgb, uniforms);
    }
    const float2 chromaCoord = lumaCoord * uniforms.chroma.xy + uniforms.chroma.zw;

    // Textures nodes wrote, and NATIVE, hold normalized code values; decoded planes as their format stores them.
    const float maxCode = float((1 << flowBitDepth) - 1);
    float3 sample;
    float3 codeScale;
    if (flowReadsNative) {
        constexpr sampler bilinear(coord::normalized, filter::linear, address::clamp_to_edge);
        sample = plane0.sample(bilinear, lumaCoord, level(0)).rgb;
        codeScale = float3(maxCode);
    } else {
        sample = sampleSource(plane0, plane1, plane2, lumaCoord, chromaCoord);
        const float decoded = uniforms.sample.x;
        codeScale = float3(flowLumaTexture ? maxCode : decoded, float2(flowChromaTexture ? maxCode : decoded));
    }
    const bool hasChroma = flowReadsNative || flowHasChroma;
    if (flowMerge != FLOW_MERGE_NONE) {
        // A frame of luma alone merges with neutral chroma, which converts to none.
        const float3 code = sample * codeScale / maxCode;
        const float2 chroma = hasChroma ? code.yz : float2(float(1 << (flowBitDepth - 1)) / maxCode);
        return flowMerge == FLOW_MERGE_NATIVE ? float3(code.x, chroma) : float3(chroma, 0.0f);
    }
    // R'G'B' adjusts saturation around BT.709 luma.
    const flow::LumaWeights weights = flowMatrix == FLOW_MATRIX_BT2020_NCL ? flow::bt2020Weights
        : flowMatrix == FLOW_MATRIX_BT601 ? flow::bt601Weights
        : flow::bt709Weights;
    float3 rgb;
    if (flowMatrix == FLOW_MATRIX_IDENTITY) {
        rgb = flow::dequantizeRGB(sample, codeScale, flowBitDepth, flowFullRange).zxy;
    } else {
        float3 ycbcr = flow::dequantize(sample, codeScale, flowBitDepth, flowFullRange);
        if (!hasChroma) {
            ycbcr.yz = 0.0f;
        }
        rgb = flow::ycbcrToRGB(ycbcr, weights);
    }
    if (flowAdjust == FLOW_TRANSFER_SDR) {
        rgb = flow::adjustColor(rgb, weights, uniforms.adjust);
    } else if (flowAdjust != FLOW_TRANSFER_NONE) {
        rgb = flow::adjustHDRColor(rgb, flowAdjust == FLOW_TRANSFER_HLG, weights, uniforms.adjust);
    }
    return lightAndToneMap(rgb, uniforms);
}

/// Premultiplied sRGB `overlay` over `rgb`, blended in the output's encoding: the overlay goes to the output primaries
/// in linear light, then to the output's transfer function, with white at `params.x` on PQ, HLG, and linear outputs.
static float3 blendOverlay(float3 rgb, texture2d<float> overlay, constant flow::OverlayUniforms& uniforms, uint2 pixel) {
    const float2 uv = (float2(pixel) + 0.5f - uniforms.rect.xy) / uniforms.rect.zw;
    if (!(all(uv >= 0.0f) && all(uv < 1.0f))) {
        return rgb;
    }
    constexpr sampler bilinear(coord::normalized, filter::linear, address::clamp_to_zero);
    const float4 sample = overlay.sample(bilinear, uv, level(0));
    if (sample.a <= 0.0f) {
        return rgb;
    }
    const float3 srgb = flow::srgbToLinear(sample.rgb / sample.a);
    const float3 linear = float3(dot(uniforms.toOutputR.xyz, srgb), dot(uniforms.toOutputG.xyz, srgb),
                                 dot(uniforms.toOutputB.xyz, srgb));
    float3 encoded;
    if (flowOverlay == FLOW_TRANSFER_SDR) {
        encoded = flow::linearToSRGB(linear);
    } else if (flowOverlay == FLOW_TRANSFER_LINEAR) {
        encoded = linear * uniforms.params.x;
    } else if (flowOverlay == FLOW_TRANSFER_PQ) {
        const float3 light = max(linear, 0.0f) * uniforms.params.x;
        encoded = float3(flow::linearToPQ(light.r), flow::linearToPQ(light.g), flow::linearToPQ(light.b));
    } else {
        encoded = flow::linearToHLG(max(linear, 0.0f) * uniforms.params.x);
    }
    // The target clamps the picture anyway; blending over the clamped one gives the same result whatever the pass count,
    // and as a redraw from an rgb10a2Unorm OUTPUT, which holds it clamped.
    return mix(flowClampsUnderOverlay ? saturate(rgb) : rgb, encoded, sample.a);
}

// One thread per target pixel, so the pass writes the whole target: the destination from its input, the letterbox
// around it in black, and the overlay over both; with FLOW_FC_WRITES_OUTPUT the picture before the overlay also goes to
// `output`, which a redraw for a new overlay reads.
[[kernel]] void flow_display(texture2d<float> plane0 [[texture(FLOW_TEXTURE_PLANE0)]],
                             texture2d<float> plane1 [[texture(FLOW_TEXTURE_PLANE1), function_constant(flowHasChroma)]],
                             texture2d<float> plane2 [[texture(FLOW_TEXTURE_PLANE2), function_constant(flowHasPlane2)]],
                             texture2d<float, access::write> target [[texture(FLOW_TEXTURE_TARGET)]],
                             texture2d<float> overlay [[texture(FLOW_TEXTURE_OVERLAY), function_constant(flowHasOverlay)]],
                             texture2d<float, access::write> output
                                 [[texture(FLOW_TEXTURE_OUTPUT), function_constant(flowWritesOutput)]],
                             constant flow::DisplayUniforms& uniforms [[buffer(FLOW_BUFFER_UNIFORMS)]],
                             constant flow::OverlayUniforms& overlayUniforms
                                 [[buffer(FLOW_BUFFER_OVERLAY), function_constant(flowHasOverlay)]],
                             constant uchar *samplerUniforms
                                 [[buffer(FLOW_BUFFER_SAMPLER), function_constant(flowSamples)]],
                             uint2 pixel [[thread_position_in_grid]]) {
    // Pixel center over the destination; covers the same pixels as a rasterized viewport.
    const float2 uv = (float2(pixel) + 0.5f - uniforms.destination.xy) / uniforms.destination.zw;
    const bool inside = all(uv >= 0.0f) && all(uv < 1.0f);
    if (!inside && !flowHasOverlay && !flowWritesOutput) {
        // Black needs no dither.
        target.write(float4(0.0f, 0.0f, 0.0f, 1.0f), pixel);
        return;
    }
    float3 rgb = inside ? videoColor(plane0, plane1, plane2, uniforms, samplerUniforms, uv) : float3(0.0f);
    // The drawable can be larger than the plan's output while the window resizes.
    if (flowWritesOutput && all(pixel < uint2(output.get_width(), output.get_height()))) {
        output.write(float4(rgb, 1.0f), pixel);
    }
    if (flowHasOverlay) {
        rgb = blendOverlay(rgb, overlay, overlayUniforms, pixel);
    }
    if (flowDither != 0) {
        rgb = flow::orderedDither(rgb, pixel, flowDither);
    }
    target.write(float4(rgb, 1.0f), pixel);
}
