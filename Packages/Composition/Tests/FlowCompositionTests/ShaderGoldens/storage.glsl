// STORAGE: the first pass stores each 8x8 block's mean luma in a storage texture and the frame's peak in a storage
// buffer, under a name no pass reads, so only its storage orders it before the second pass, which shades from both.
// Both overwrite what they store, so redrawing the frame draws the same.
//!BUFFER STATS
//!VAR uint peak
//!STORAGE

//!TEXTURE BLOCKS
//!SIZE 20 12
//!FORMAT r16f
//!STORAGE

//!HOOK MAIN
//!BIND HOOKED
//!BIND STATS
//!BIND BLOCKS
//!WIDTH HOOKED.w 8 /
//!HEIGHT HOOKED.h 8 /
//!SAVE BLOCK_MEANS
//!COMPUTE 1 1
//!DESC storage block means
void hook() {
    ivec2 block = ivec2(gl_WorkGroupID.xy);
    float sum = 0.0;
    for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
            vec2 pos = (vec2(block * 8 + ivec2(x, y)) + 0.5) * HOOKED_pt;
            sum += dot(HOOKED_tex(pos).rgb, vec3(0.2126, 0.7152, 0.0722));
        }
    }
    float mean = sum / 64.0;
    imageStore(BLOCKS, block, vec4(mean));
    atomicMax(peak, uint(mean * 1000.0 + 0.5));
    imageStore(out_image, block, vec4(mean));
}

//!HOOK MAIN
//!BIND HOOKED
//!BIND STATS
//!BIND BLOCKS
//!DESC storage shade
vec4 hook() {
    vec4 color = HOOKED_tex(HOOKED_pos);
    ivec2 block = ivec2(HOOKED_pos * HOOKED_size) / 8;
    float mean = imageLoad(BLOCKS, block).x;
    float level = mean / max(float(peak) / 1000.0, 0.001);
    return vec4(mix(color.rgb, vec3(level), 0.5), color.a);
}
