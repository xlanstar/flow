// Constants and uniforms of FlowEffects' sampler functions (`Metal4SamplerNode`); mirrored in Swift.
#pragma once

#include <metal_stdlib>

// Function constant of effects_scale: the filter family (`ScalerFilter.kernel`).
#define EFFECTS_FC_FILTER 0
#define EFFECTS_FILTER_CUBIC 0
#define EFFECTS_FILTER_LANCZOS 1
#define EFFECTS_FILTER_SPLINE36 2
#define EFFECTS_FILTER_EWA 3

// Taps per axis at most; past it, downscaling stops widening the filter.
#define EFFECTS_MAX_TAPS 32

namespace effects {

/// `uniforms` of effects_scale; mirrored by `ScaleUniforms` in Swift.
struct ScaleUniforms {
    /// x: half the taps per axis at 1:1 or upscaling, in input texels; y, z: b, c of a cubic.
    metal::float4 filter;
    /// EWA: x the radius squared, y the table's last index.
    metal::float4 table;
    /// EWA: the weights over the distance squared.
    constant float *weights;
};

/// `uniforms` of effects_sharpen; mirrored by `SharpenUniforms` in Swift.
struct SharpenUniforms {
    /// x: the negative lobe at full contrast, -1/8 (soft) to -1/5 (sharp).
    metal::float4 peak;
};

}  // namespace effects
