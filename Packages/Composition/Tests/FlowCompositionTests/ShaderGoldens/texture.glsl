// Textures: luma through a 1D color ramp (LINEAR, CLAMP), times a 2x2 pattern tiled over the picture (NEAREST,
// REPEAT) in r16f, which libplacebo fills from 32-bit floats.
//!TEXTURE RAMP
//!SIZE 4
//!FORMAT rgba8
//!FILTER LINEAR
//!BORDER CLAMP
200020ff2040c0ffe0c040fffffff0ff

//!TEXTURE CHECKER
//!SIZE 2 2
//!FORMAT r16f
//!FILTER NEAREST
//!BORDER REPEAT
0000803f3333733f3333733f0000803f

//!HOOK MAIN
//!BIND HOOKED
//!BIND RAMP
//!BIND CHECKER
//!DESC color ramp
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    float luma = dot(color.rgb, vec3(0.2126, 0.7152, 0.0722));
    vec3 ramp = texture(RAMP, (luma * 3.0 + 0.5) / 4.0).rgb;
    float checker = texture(CHECKER, HOOKED_pos * HOOKED_size / 8.0).x;
    return vec4(ramp * checker, color.a);
}
