// OUTPUT: a vignette at the output's size.
//!HOOK OUTPUT
//!BIND HOOKED
//!DESC vignette
vec4 hook() {
    vec2 centered = HOOKED_pos - 0.5;
    centered.x *= HOOKED_size.x / HOOKED_size.y;
    return HOOKED_tex(HOOKED_pos) * vec4(vec3(1.0 - 0.8 * dot(centered, centered)), 1.0);
}
