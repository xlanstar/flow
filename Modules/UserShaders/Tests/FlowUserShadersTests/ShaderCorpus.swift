/// Hand-written shaders with the header structure of common mpv shaders; the bodies are stand-ins, not the originals.
enum ShaderCorpus {
    /// FSRCNNX: luma doubling in feature, mapping, sub-pixel, and aggregation passes chained through `//!SAVE`.
    static let fsrcnnx = """
    // FSRCNNX-style structure.

    //!DESC feature map 1
    //!HOOK LUMA
    //!WHEN OUTPUT.w LUMA.w / 1.3 > OUTPUT.h LUMA.h / 1.3 > *
    //!BIND LUMA
    //!SAVE FEATURE1
    //!COMPONENTS 4
    vec4 hook() {
        vec4 res = vec4(0.1, -0.2, 0.3, 0.0);
        res += vec4(0.5, 0.25, -0.125, 1.0) * LUMA_texOff(vec2(-1.0, -1.0)).x;
        return res;
    }

    //!DESC mapping 1
    //!HOOK LUMA
    //!WHEN OUTPUT.w LUMA.w / 1.3 > OUTPUT.h LUMA.h / 1.3 > *
    //!BIND FEATURE1
    //!SAVE MODEL1
    //!COMPONENTS 4
    vec4 hook() {
        return max(FEATURE1_tex(FEATURE1_pos), vec4(0.0));
    }

    //!DESC aggregation
    //!HOOK LUMA
    //!WHEN OUTPUT.w LUMA.w / 1.3 > OUTPUT.h LUMA.h / 1.3 > *
    //!BIND MODEL1
    //!WIDTH MODEL1.w 2 *
    //!HEIGHT MODEL1.h 2 *
    //!COMPONENTS 1
    vec4 hook() {
        vec2 fcoord = fract(MODEL1_pos * MODEL1_size);
        return vec4(MODEL1_texOff(-fcoord + vec2(0.5)).x, 0.0, 0.0, 1.0);
    }
    """

    /// RAVU: a lookup table texture and compute passes, the second one doubling with an offset.
    static let ravu = """
    //!TEXTURE ravu_lut3
    //!SIZE 2 2
    //!FORMAT rgba16hf
    //!FILTER NEAREST
    \(String(repeating: "003c0038", count: 8))

    //!DESC RAVU (step1, r3, compute)
    //!HOOK LUMA
    //!BIND HOOKED
    //!BIND ravu_lut3
    //!SAVE ravu_int11
    //!WHEN HOOKED.w OUTPUT.w < HOOKED.h OUTPUT.h < *
    //!COMPUTE 32 8
    shared float inp[100];
    void hook() {
        imageStore(out_image, ivec2(gl_GlobalInvocationID.xy), vec4(texture(ravu_lut3, vec2(0.5)).x));
    }

    //!DESC RAVU (step2, r3, compute)
    //!HOOK LUMA
    //!BIND HOOKED
    //!BIND ravu_int11
    //!WIDTH 2 HOOKED.w *
    //!HEIGHT 2 HOOKED.h *
    //!OFFSET -0.500000 -0.500000
    //!WHEN HOOKED.w OUTPUT.w < HOOKED.h OUTPUT.h < *
    //!COMPUTE 64 16 32 8
    void hook() {
        imageStore(out_image, ivec2(gl_GlobalInvocationID.xy), ravu_int11_tex(ravu_int11_pos));
    }
    """

    /// Anime4K: `MAIN` passes with macro-heavy bodies and a final doubling.
    static let anime4K = """
    // Anime4K-style structure.

    //!DESC Anime4K-Upscale-CNN-x2-(Conv-4x3x3x3)
    //!HOOK MAIN
    //!BIND MAIN
    //!SAVE conv2d_tf
    //!WIDTH MAIN.w
    //!HEIGHT MAIN.h
    //!COMPONENTS 4
    //!WHEN OUTPUT.w MAIN.w / 1.200 > OUTPUT.h MAIN.h / 1.200 > *
    #define go_0(x_off, y_off) (MAIN_texOff(vec2(x_off, y_off)))
    vec4 hook() {
        return go_0(-1.0, -1.0);
    }

    //!DESC Anime4K-Upscale-CNN-x2-(Depth-to-Space)
    //!HOOK MAIN
    //!BIND MAIN
    //!BIND conv2d_tf
    //!SAVE MAIN
    //!WIDTH conv2d_tf.w 2 *
    //!HEIGHT conv2d_tf.h 2 *
    //!WHEN OUTPUT.w MAIN.w / 1.200 > OUTPUT.h MAIN.h / 1.200 > *
    vec4 hook() {
        return MAIN_tex(MAIN_pos) + conv2d_tf_tex(conv2d_tf_pos);
    }
    """

    /// ArtCNN: luma passes that keep the size until the last one.
    static let artCNN = """
    //!DESC ArtCNN C4F16 (Input)
    //!HOOK LUMA
    //!BIND LUMA
    //!SAVE conv2d_in
    //!WIDTH LUMA.w
    //!HEIGHT LUMA.h
    //!COMPONENTS 1
    vec4 hook() {
        return LUMA_tex(LUMA_pos);
    }

    //!DESC ArtCNN C4F16 (Depth-To-Space)
    //!HOOK LUMA
    //!BIND conv2d_in
    //!WIDTH LUMA.width 2 *
    //!HEIGHT LUMA.height 2 *
    //!WHEN OUTPUT.w LUMA.w 1.2 * > OUTPUT.h LUMA.h 1.2 * > *
    //!COMPONENTS 1
    vec4 hook() {
        return conv2d_in_tex(conv2d_in_pos);
    }
    """

    /// KrigBilateral: chroma passes that read luma, the last aligned to it.
    static let krigBilateral = """
    //!HOOK CHROMA
    //!BIND LUMA
    //!BIND HOOKED
    //!SAVE LOWRES_Y
    //!WIDTH LUMA.w
    //!WHEN CHROMA.w LUMA.w <
    //!DESC KrigBilateral Downscaling Y pass 1
    vec4 hook() {
        return LUMA_tex(LUMA_pos);
    }

    //!HOOK CHROMA
    //!BIND HOOKED
    //!BIND LUMA
    //!BIND LOWRES_Y
    //!WIDTH LUMA.w
    //!HEIGHT LUMA.h
    //!WHEN CHROMA.w LUMA.w <
    //!OFFSET ALIGN
    //!DESC KrigBilateral Upscaling UV
    vec4 hook() {
        return vec4(HOOKED_tex(HOOKED_pos).xy, LOWRES_Y_tex(LOWRES_Y_pos).x, 1.0);
    }
    """

    /// SSimSuperRes: `POSTKERNEL` passes that read `PREKERNEL` and the native crop.
    static let ssimSuperRes = """
    //!HOOK POSTKERNEL
    //!BIND PREKERNEL
    //!BIND HOOKED
    //!SAVE LOWRES
    //!WIDTH PREKERNEL.w
    //!HEIGHT PREKERNEL.h
    //!WHEN NATIVE_CROPPED.h POSTKERNEL.h <
    //!COMPONENTS 4
    //!DESC SSimSuperRes Downscaling I
    vec4 hook() {
        return HOOKED_tex(HOOKED_pos);
    }

    //!HOOK POSTKERNEL
    //!BIND HOOKED
    //!BIND PREKERNEL
    //!BIND LOWRES
    //!WHEN NATIVE_CROPPED.h POSTKERNEL.h <
    //!DESC SSimSuperRes final pass
    vec4 hook() {
        return HOOKED_tex(HOOKED_pos) + PREKERNEL_tex(PREKERNEL_pos) - LOWRES_tex(LOWRES_pos);
    }
    """

    /// libplacebo extensions: parameters of each type and mode, and a buffer.
    static let parameters = """
    //!PARAM strength
    //!DESC Sharpening strength
    //!TYPE float
    //!MINIMUM 0.0
    //!MAXIMUM 2.0
    0.5

    //!PARAM mode
    //!TYPE ENUM int
    fast
    quality

    //!PARAM taps
    //!TYPE DEFINE
    //!MINIMUM 2
    //!MAXIMUM 8
    4

    //!PARAM radius
    //!TYPE CONSTANT uint
    //!MAXIMUM 4
    2

    //!PARAM seed
    //!TYPE DYNAMIC int
    -3

    //!BUFFER weights
    //!VAR float scale
    //!VAR vec4 kernel[2]
    //!STORAGE

    //!HOOK MAIN
    //!BIND HOOKED
    //!BIND weights
    //!WHEN mode quality = strength 0 > *
    vec4 hook() {
    #if taps == 4
        return HOOKED_tex(HOOKED_pos) * strength * scale;
    #else
        return HOOKED_tex(HOOKED_pos);
    #endif
    }
    """

    /// Flow MSL: `//!FLOW` first, then the same blocks.
    static let metal = """
    //!FLOW 1
    //!HOOK MAIN
    //!BIND HOOKED
    //!DESC invert
    float4 hook() {
        return 1 - HOOKED_tex(HOOKED_pos);
    }
    """
}
