// A LUMA hook in the form FlowUserShaders gives it: the mpv prelude's textures and sizes as loose uniforms,
// HOOKED_pos and HOOKED_tex as defines.
uniform sampler2D HOOKED_raw;
uniform sampler2D UNUSED_raw;
uniform vec2 HOOKED_pt;
uniform float HOOKED_mul;
uniform float strength;
uniform mat2 HOOKED_rot;

layout(location = 0) out vec4 out_color;

vec4 hook() {
    vec4 center = HOOKED_tex(HOOKED_pos);
    // Neighbors along the source's axes, which HOOKED_rot turns into the hooked texture's.
    vec2 dx = HOOKED_rot * vec2(HOOKED_pt.x, 0.0);
    vec2 dy = HOOKED_rot * vec2(0.0, HOOKED_pt.y);
    vec4 blur = HOOKED_tex(HOOKED_pos + dx) + HOOKED_tex(HOOKED_pos - dx) + HOOKED_tex(HOOKED_pos + dy)
        + HOOKED_tex(HOOKED_pos - dy);
    return center + strength * (center - 0.25 * blur);
}

void main() {
    out_color = hook();
}
