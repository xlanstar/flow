// A LUMA pass saves edges at half size; a later MAIN pass binds them.
//!HOOK LUMA
//!BIND HOOKED
//!SAVE EDGES
//!WIDTH HOOKED.w 2 /
//!HEIGHT HOOKED.h 2 /
//!COMPONENTS 1
//!DESC edges
vec4 hook() {
    float dx = HOOKED_texOff(vec2(1.0, 0.0)).x - HOOKED_texOff(vec2(-1.0, 0.0)).x;
    float dy = HOOKED_texOff(vec2(0.0, 1.0)).x - HOOKED_texOff(vec2(0.0, -1.0)).x;
    return vec4(sqrt(dx * dx + dy * dy), 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND EDGES
//!DESC edges over the picture
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return vec4(mix(color.rgb, vec3(1.0, 0.0, 1.0), clamp(EDGES_tex(EDGES_pos).x * 2.0, 0.0, 1.0)), color.a);
}
