// NATIVE: Y'CbCr at luma size; swaps Cb and Cr and darkens toward the bottom.
//!HOOK NATIVE
//!BIND HOOKED
//!DESC swap chroma
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return vec4(color.x * (1.0 - 0.3 * HOOKED_pos.y), color.z, color.y, color.a);
}
