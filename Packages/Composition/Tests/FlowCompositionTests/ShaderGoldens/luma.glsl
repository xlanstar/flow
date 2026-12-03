// LUMA: unsharp mask from the four neighbors, through HOOKED_texOff and HOOKED_pt.
//!HOOK LUMA
//!BIND HOOKED
//!DESC sharpen luma
vec4 hook() {
    float center = HOOKED_texOff(vec2(0.0, 0.0)).x;
    float sum = HOOKED_texOff(vec2(-1.0, 0.0)).x + HOOKED_texOff(vec2(1.0, 0.0)).x
        + HOOKED_tex(HOOKED_pos + HOOKED_pt * vec2(0.0, -1.0)).x + HOOKED_tex(HOOKED_pos + HOOKED_pt * vec2(0.0, 1.0)).x;
    return vec4(clamp(center + 0.6 * (4.0 * center - sum), 0.0, 1.0), 0.0, 0.0, 1.0);
}
