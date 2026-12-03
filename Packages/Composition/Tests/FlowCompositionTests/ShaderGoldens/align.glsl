// OFFSET and ALIGN: a LUMA pass declares its picture moved a quarter pixel, the next aligns it again; a CHROMA pass
// aligns chroma at luma size, so its positions include the chroma location. Each adds a term of where it samples.
//!HOOK LUMA
//!BIND HOOKED
//!OFFSET 0.25 0.0
//!DESC moved luma
vec4 hook() {
    return HOOKED_tex(HOOKED_pos);
}

//!HOOK LUMA
//!BIND HOOKED
//!OFFSET ALIGN
//!DESC aligned luma
vec4 hook() {
    float phase = sin(6.2831853 * HOOKED_pos.x * HOOKED_size.x);
    return vec4(HOOKED_tex(HOOKED_pos).x + 0.05 * phase, 0.0, 0.0, 1.0);
}

//!HOOK CHROMA
//!BIND HOOKED
//!BIND LUMA
//!WIDTH LUMA.w
//!HEIGHT LUMA.h
//!OFFSET ALIGN
//!DESC chroma at luma size
vec4 hook() {
    vec2 phase = sin(6.2831853 * HOOKED_pos * HOOKED_size);
    return vec4(HOOKED_tex(HOOKED_pos).xy + 0.05 * phase, 0.0, 1.0);
}
