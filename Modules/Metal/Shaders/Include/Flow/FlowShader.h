// Flow Shader ABI for Metal shaders (docs/architecture/modules.md#metal): ShaderABI.h, and the sampler function's
// declaration. Breaking changes bump FLOW_SHADER_ABI_MAJOR.
#pragma once

#include <metal_stdlib>

#include "ShaderABI.h"

/// A sampler node's function (`Metal4SamplerNode`), linked under this name with FLOW_FC_SAMPLER: `input` sampled at
/// normalized `position`, `scale` input texels per output pixel along each of its axes; `uniforms` are the node's for
/// this frame (FLOW_BUFFER_SAMPLER).
[[visible]] metal::float4 flow_sample(metal::texture2d<float> input, metal::float2 position, metal::float2 scale,
                                      constant void *uniforms);

// In a module's shaders: sampler function `name` has `flow_sample`'s signature, which linking needs.
#define FLOW_SAMPLER(name) \
    static_assert(metal::is_same_v<decltype(name), decltype(flow_sample)>, #name " must have flow_sample's signature")
