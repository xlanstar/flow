// MAIN binds LUMA, the decoded luma plane another hook saved.
//!HOOK MAIN
//!BIND HOOKED
//!BIND LUMA
//!DESC luma into red
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return vec4(LUMA_tex(LUMA_pos).x, color.gb, color.a);
}
