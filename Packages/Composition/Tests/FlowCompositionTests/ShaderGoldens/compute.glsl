// COMPUTE: a 3x3 box blur through shared memory; 8x8 threads write a 16x16 block, 2x2 pixels each.
//!HOOK MAIN
//!BIND HOOKED
//!COMPUTE 16 16 8 8
//!DESC shared box blur
shared vec3 tile[18][18];

void hook() {
    ivec2 base = ivec2(gl_WorkGroupID.xy) * 16;
    for (uint y = gl_LocalInvocationID.y; y < 18u; y += 8u) {
        for (uint x = gl_LocalInvocationID.x; x < 18u; x += 8u) {
            tile[y][x] = HOOKED_tex((vec2(base + ivec2(x, y)) - 0.5) * HOOKED_pt).rgb;
        }
    }
    barrier();
    for (uint dy = 0u; dy < 2u; dy++) {
        for (uint dx = 0u; dx < 2u; dx++) {
            ivec2 local = ivec2(gl_LocalInvocationID.xy * 2u + uvec2(dx, dy));
            vec3 sum = vec3(0.0);
            for (int j = 0; j < 3; j++) {
                for (int i = 0; i < 3; i++) {
                    sum += tile[local.y + j][local.x + i];
                }
            }
            imageStore(out_image, base + local, vec4(sum / 9.0, 1.0));
        }
    }
}
