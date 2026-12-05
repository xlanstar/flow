// BUFFER: a uniform block in std140, which pads the matrix's columns and the array's elements to 16 bytes and aligns
// the vec3 after the float to 16: a color matrix, per-channel gains, a lift, and an offset.
//!BUFFER GRADE
//!VAR mat3 grade
//!VAR float gains[3]
//!VAR float lift
//!VAR vec3 offset
cdcc4c3fcdcccc3dcdcc4c3d000000009a99193e0000403fcdcccc3d00000000
cdcc4c3d9a99193e9a99593f00000000cdcc8c3f000000000000000000000000
3333733f0000000000000000000000006666863f000000000000000000000000
0ad7a33c0000000000000000000000000ad7233d000000008fc2f5bc

//!HOOK MAIN
//!BIND HOOKED
//!BIND GRADE
//!DESC uniform buffer grade
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    vec3 graded = grade * color.rgb * vec3(gains[0], gains[1], gains[2]) + offset + lift;
    return vec4(graded, color.a);
}
