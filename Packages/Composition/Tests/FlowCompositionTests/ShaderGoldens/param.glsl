// Parameters of each kind, set by the case's options: a uniform float, a CONSTANT int, and an ENUM DEFINE.
//!PARAM strength
//!DESC How much to tint
//!TYPE float
//!MINIMUM 0.0
//!MAXIMUM 1.0
0.5

//!PARAM taps
//!TYPE CONSTANT int
//!MINIMUM 1
//!MAXIMUM 4
1

//!PARAM tint
//!TYPE ENUM DEFINE
red
green
blue

//!HOOK MAIN
//!BIND HOOKED
//!DESC blur and tint
vec4 hook() {
    vec4 sum = vec4(0.0);
    for (int i = -taps; i <= taps; i++) {
        sum += HOOKED_texOff(vec2(float(i), 0.0));
    }
    vec4 color = sum / float(2 * taps + 1);
#if tint == blue
    vec3 target = vec3(0.0, 0.0, 1.0);
#elif tint == green
    vec3 target = vec3(0.0, 1.0, 0.0);
#else
    vec3 target = vec3(1.0, 0.0, 0.0);
#endif
    return vec4(mix(color.rgb, target, strength), color.a);
}
