// CHROMA: rotates the hue and blends in the right neighbor, at chroma's own size.
//!HOOK CHROMA
//!BIND HOOKED
//!DESC rotate chroma
vec4 hook() {
    vec2 chroma = mix(HOOKED_tex(HOOKED_pos).xy, HOOKED_texOff(vec2(1.0, 0.0)).xy, 0.5) - 0.5;
    return vec4(vec2(chroma.y, -chroma.x) * 1.2 + 0.5, 0.0, 1.0);
}
