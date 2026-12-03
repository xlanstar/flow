// Chroma from luma, as KrigBilateral: luma brought to chroma size in two passes saving the same name, the second's
// WHEN reading LUMA it does not bind; then chroma at luma size, aligned, nudged by the luma detail it lacks.
//!HOOK CHROMA
//!BIND LUMA
//!BIND HOOKED
//!SAVE LOWRES
//!WIDTH LUMA.w
//!WHEN CHROMA.w LUMA.w <
//!DESC luma down vertically
vec4 hook() {
    float sum = 0.0;
    for (float k = -1.0; k <= 1.0; k++) {
        sum += LUMA_tex(LUMA_pos + vec2(0.0, k) * LUMA_pt).x;
    }
    return vec4(sum / 3.0, 0.0, 0.0, 1.0);
}

//!HOOK CHROMA
//!BIND LOWRES
//!BIND HOOKED
//!SAVE LOWRES
//!WHEN CHROMA.w LUMA.w <
//!DESC luma down horizontally
vec4 hook() {
    return vec4(0.5 * (LOWRES_texOff(vec2(-0.5, 0.0)).x + LOWRES_texOff(vec2(0.5, 0.0)).x), 0.0, 0.0, 1.0);
}

//!HOOK CHROMA
//!BIND HOOKED
//!BIND LUMA
//!BIND LOWRES
//!WIDTH LUMA.w
//!HEIGHT LUMA.h
//!OFFSET ALIGN
//!DESC chroma up from luma
vec4 hook() {
    float detail = LUMA_tex(LUMA_pos).x - LOWRES_tex(LOWRES_pos).x;
    return vec4(HOOKED_tex(HOOKED_pos).xy + vec2(1.5, -1.5) * detail, 0.0, 1.0);
}
