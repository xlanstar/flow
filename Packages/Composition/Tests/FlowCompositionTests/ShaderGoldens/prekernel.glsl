// PREKERNEL: halves the light before the scaler, by x; linearize reads the source's transfer function in any light, as libplacebo's.
//!HOOK PREKERNEL
//!BIND HOOKED
//!DESC halve light by x
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return delinearize(linearize(color) * vec4(vec3(1.0 - 0.5 * HOOKED_pos.x), 1.0));
}
