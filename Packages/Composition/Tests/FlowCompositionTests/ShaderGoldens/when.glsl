// WHEN: the first pass runs (wide enough), the second never (too narrow), the third only when `enable` is 0.
//!PARAM enable
//!TYPE int
1

//!HOOK MAIN
//!BIND HOOKED
//!WHEN HOOKED.w 100 >
//!DESC halve green
vec4 hook() {
    return HOOKED_tex(HOOKED_pos) * vec4(1.0, 0.5, 1.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!WHEN HOOKED.w 1000 >
//!DESC red
vec4 hook() {
    return vec4(1.0, 0.0, 0.0, 1.0);
}

//!HOOK MAIN
//!BIND HOOKED
//!WHEN enable !
//!DESC green
vec4 hook() {
    return vec4(0.0, 1.0, 0.0, 1.0);
}
