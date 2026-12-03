// A 2x luma doubler: bilinear plus a term of the sub-pixel position; the main scaler brings it back down.
//!HOOK LUMA
//!BIND HOOKED
//!WIDTH HOOKED.w 2 *
//!HEIGHT HOOKED.h 2 *
//!DESC double luma
vec4 hook() {
    vec2 phase = fract(HOOKED_pos * HOOKED_size - 0.5);
    return vec4(HOOKED_tex(HOOKED_pos).x + 0.2 * phase.x * phase.x - 0.1 * phase.y, 0.0, 0.0, 1.0);
}
