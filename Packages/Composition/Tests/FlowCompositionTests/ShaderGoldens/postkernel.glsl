// POSTKERNEL: halves the light after the scaler, by y; linearize reads the source's transfer function in any light, as libplacebo's.
//!HOOK POSTKERNEL
//!BIND HOOKED
//!DESC halve light by y
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    return delinearize(linearize(color) * vec4(vec3(1.0 - 0.5 * HOOKED_pos.y), 1.0));
}
