// MAIN: inverts more toward the right, so a wrong HOOKED_pos shows.
//!HOOK MAIN
//!BIND HOOKED
//!DESC invert by x
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return vec4(mix(color.rgb, vec3(1.0) - color.rgb, HOOKED_pos.x), color.a);
}
