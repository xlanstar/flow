// Doubles luma, then halves it again with a weight per sub-pixel, so a misplaced sub-pixel shows.
//!HOOK LUMA
//!BIND HOOKED
//!WIDTH HOOKED.w 2 *
//!HEIGHT HOOKED.h 2 *
//!DESC double luma
vec4 hook() {
    vec2 phase = fract(HOOKED_pos * HOOKED_size - 0.5);
    return vec4(HOOKED_tex(HOOKED_pos).x + 0.3 * phase.x - 0.2 * phase.y, 0.0, 0.0, 1.0);
}

//!HOOK LUMA
//!BIND HOOKED
//!WIDTH HOOKED.w 2 /
//!HEIGHT HOOKED.h 2 /
//!DESC halve luma
vec4 hook() {
    float value = 0.1 * HOOKED_texOff(vec2(-0.5, -0.5)).x + 0.2 * HOOKED_texOff(vec2(0.5, -0.5)).x
        + 0.3 * HOOKED_texOff(vec2(-0.5, 0.5)).x + 0.4 * HOOKED_texOff(vec2(0.5, 0.5)).x;
    return vec4(value, 0.0, 0.0, 1.0);
}
