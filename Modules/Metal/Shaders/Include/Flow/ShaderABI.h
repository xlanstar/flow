// Flow Shader ABI (docs/architecture/modules.md#metal): binding indices, function constants, the uniforms of the
// built-in display pass, and the frame constants of user shaders. Metal shaders include it through FlowShader.h, and
// Swift imports it as the C module FlowShaderABI. Modules/Metal holds the original; Packages/ModuleSDK an equal copy for
// third-party modules. Breaking changes bump FLOW_SHADER_ABI_MAJOR.
#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#define FLOW_ABI_FLOAT2 metal::float2
#define FLOW_ABI_FLOAT4 metal::float4
#define FLOW_ABI_INT int
#define FLOW_ABI_UINT uint
#else
#include <simd/simd.h>
#include <stdint.h>
#define FLOW_ABI_FLOAT2 simd_float2
#define FLOW_ABI_FLOAT4 simd_float4
#define FLOW_ABI_INT int32_t
#define FLOW_ABI_UINT uint32_t
#endif

#define FLOW_SHADER_ABI_MAJOR 9

// Argument table indices. Source plane i binds to FLOW_TEXTURE_PLANE0 + i.
#define FLOW_BUFFER_UNIFORMS 0
#define FLOW_BUFFER_OVERLAY 1
#define FLOW_BUFFER_SAMPLER 2
#define FLOW_TEXTURE_PLANE0 0
#define FLOW_TEXTURE_PLANE1 1
#define FLOW_TEXTURE_PLANE2 2
#define FLOW_TEXTURE_TARGET 3
#define FLOW_TEXTURE_OVERLAY 4
#define FLOW_TEXTURE_OUTPUT 5

// Function constants of the built-in display pass.
#define FLOW_FC_MATRIX 0
#define FLOW_FC_FULL_RANGE 1
#define FLOW_FC_BIT_DEPTH 2
#define FLOW_FC_TONE_MAP 3
#define FLOW_FC_ADJUST 4
#define FLOW_FC_OVERLAY 5
#define FLOW_FC_PLANES 6
#define FLOW_FC_INPUT 7
#define FLOW_FC_WRITES_OUTPUT 8
#define FLOW_FC_LINEARIZE 9
#define FLOW_FC_SIGMOIDIZE 10
#define FLOW_FC_UNSIGMOIDIZE 11
#define FLOW_FC_DELINEARIZE 12
#define FLOW_FC_ENCODE 13
// Bits per channel to dither to (`flow::orderedDither`), 0 for none.
#define FLOW_FC_DITHER 14
// Bool: the pass fetches its input with the linked `flow_sample`: a sampler node's.
#define FLOW_FC_SAMPLER 15
// Bool: the pass writes a fixed-point target, so the overlay blends over the picture clamped to [0, 1] as the target holds
// it.
#define FLOW_FC_CLAMPS_UNDER_OVERLAY 16
// FLOW_PLANE_TEXTURE_* bits: planes a node wrote in place of the decoded ones, normalized code values.
#define FLOW_FC_PLANE_TEXTURES 17
// FLOW_MERGE_* value: the pass writes the planes without converting them.
#define FLOW_FC_MERGE 18

// FLOW_FC_INPUT values: what plane 0 holds. RGB is an earlier pass's output (docs/architecture/rendering.md#displayruntime):
// non-linear R'G'B' sampled at FLOW_TEXTURE_PLANE0, with no other planes.
#define FLOW_INPUT_PLANES 0
#define FLOW_INPUT_RGB 1
// Y'CbCr normalized code values at luma size (`NATIVE`) at FLOW_TEXTURE_PLANE0, with no other planes.
#define FLOW_INPUT_NATIVE 2

// FLOW_FC_PLANE_TEXTURES bits. Plane 0 holds Y'; plane 1 Cb and Cr in its first two channels, with no plane 2.
#define FLOW_PLANE_TEXTURE_LUMA 1
#define FLOW_PLANE_TEXTURE_CHROMA 2

// FLOW_FC_MERGE values: R'G'B', or normalized code values of Y'CbCr (`NATIVE`) or of Cb and Cr alone.
#define FLOW_MERGE_NONE 0
#define FLOW_MERGE_NATIVE 1
#define FLOW_MERGE_CHROMA 2

// FLOW_FC_PLANES values: how the source is split into planes (`VideoPixelFormat.PlaneLayout`). Luma has no plane 1;
// only three-plane sources have plane 2.
#define FLOW_PLANES_BIPLANAR 0
#define FLOW_PLANES_LUMA 1
#define FLOW_PLANES_TRIPLANAR 2

// FLOW_FC_MATRIX values. Identity: G, B, R in the Y', Cb, Cr samples, each at luma's range.
#define FLOW_MATRIX_BT601 0
#define FLOW_MATRIX_BT709 1
#define FLOW_MATRIX_BT2020_NCL 2
#define FLOW_MATRIX_IDENTITY 3

// FLOW_FC_ADJUST, FLOW_FC_OVERLAY, FLOW_FC_LINEARIZE, FLOW_FC_DELINEARIZE, and FLOW_FC_ENCODE values: the transfer
// function the step works in, or none without the step. Adjustments act in the source's light (SDR: the signal as it
// is); overlays, which are sRGB, are encoded for the output (SDR: the sRGB curve; linear: extended range, 1 = SDR
// white); linearization goes between the source's transfer function (SDR: a 2.4 power) and display light, 1 = SDR
// white; encoding takes display light to the output after tone mapping (SDR: the sRGB curve; linear: as it is).
// FLOW_FC_TONE_MAP, FLOW_FC_SIGMOIDIZE, and FLOW_FC_UNSIGMOIDIZE are bools.
#define FLOW_TRANSFER_NONE 0
#define FLOW_TRANSFER_SDR 1
#define FLOW_TRANSFER_PQ 2
#define FLOW_TRANSFER_HLG 3
#define FLOW_TRANSFER_LINEAR 4

// SDR white in cd/m² (BT.2408), display light 1; `DisplayStep.sdrWhite`.
#define FLOW_SDR_WHITE 203.0f

// Name a sampler node's function links under: `flow_sample` in FlowShader.h.
#define FLOW_SAMPLE_FUNCTION "flow_sample"

#ifdef __METAL_VERSION__
namespace flow {
#endif

/// Per-frame constants of the built-in display pass; Swift imports it from FlowShaderABI (11 × float4).
struct DisplayUniforms {
    /// Destination rectangle in target pixels: origin, size.
    FLOW_ABI_FLOAT4 destination;
    /// Luma texture coordinate = (dot(lumaX.xyz, p), dot(lumaY.xyz, p)), p = (u, v, 1) over the destination rectangle.
    FLOW_ABI_FLOAT4 lumaX;
    FLOW_ABI_FLOAT4 lumaY;
    /// Chroma texture coordinate = luma * chroma.xy + chroma.zw (subsampling and chroma location).
    FLOW_ABI_FLOAT4 chroma;
    /// Tone mapping (`flow::toneMap`): source peak as a PQ signal, target peak over it (PQ), knee start. Unused without
    /// FLOW_FC_TONE_MAP.
    FLOW_ABI_FLOAT4 toneMap;
    /// Color adjustment (`flow::adjustColor`): saturation, contrast, brightness, 1 / gamma. Unused without FLOW_FC_ADJUST.
    FLOW_ABI_FLOAT4 adjust;
    /// x: code value of a normalized sample of a decoded plane (`flow::dequantize`), from bit depth and alignment; zw:
    /// `flow_sample`'s `scale` with FLOW_FC_SAMPLER.
    FLOW_ABI_FLOAT4 sample;
    /// Sigmoid curve (`flow::sigmoidize`): center, slope, offset, scale. Unused without FLOW_FC_SIGMOIDIZE or
    /// FLOW_FC_UNSIGMOIDIZE.
    FLOW_ABI_FLOAT4 sigmoid;
    /// Rows of the linear source → output primaries matrix (`flow::encode`). Unused without FLOW_FC_ENCODE.
    FLOW_ABI_FLOAT4 toOutputR;
    FLOW_ABI_FLOAT4 toOutputG;
    FLOW_ABI_FLOAT4 toOutputB;
};

/// Constants of an overlay drawn this frame; Swift imports it from FlowShaderABI (5 × float4).
struct OverlayUniforms {
    /// Overlay rectangle in target pixels: origin, size.
    FLOW_ABI_FLOAT4 rect;
    /// Rows of the linear BT.709 → output primaries matrix.
    FLOW_ABI_FLOAT4 toOutputR;
    FLOW_ABI_FLOAT4 toOutputG;
    FLOW_ABI_FLOAT4 toOutputB;
    /// x: overlay white in linear light on PQ and HLG outputs (1 = 10000 cd/m²) and linear ones (1 = SDR white).
    FLOW_ABI_FLOAT4 params;
};

/// Per-frame constants of a user shader's pass (`Metal4NodePass.storeFrameInfo`, docs/architecture/modules.md#usershaders);
/// Swift imports it from FlowShaderABI (48 bytes, the same in GLSL's std140). Fields are only appended and
/// FLOW_TRANSFER_* never change, whatever FLOW_SHADER_ABI_MAJOR: modules get its length with it (FlowMetal4NodePass).
struct FlowFrameInfo {
    /// xy: the source picture's size in pixels (mpv `input_size`); zw: the video's size in the output (`target_size`).
    FLOW_ABI_FLOAT4 size;
    /// The source crop's origin in pixels (mpv `tex_offset`): 0, without cropping.
    FLOW_ABI_FLOAT2 textureOffset;
    /// Frames the pipeline drew before this one (mpv `frame`).
    FLOW_ABI_UINT frame;
    /// A new value in [0, 1) each frame (mpv `random`).
    float random;
    /// The source's FLOW_TRANSFER_* (SDR, PQ, or HLG): what `linearize` undoes.
    FLOW_ABI_INT transfer;
};

#ifdef __METAL_VERSION__
} // namespace flow
#endif

#undef FLOW_ABI_FLOAT2
#undef FLOW_ABI_FLOAT4
#undef FLOW_ABI_INT
#undef FLOW_ABI_UINT
