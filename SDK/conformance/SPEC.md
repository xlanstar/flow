# Conformance spec

The standard example module of each language: `SyntheticModule.c` (its nodes in `SyntheticNode.m`) and `SDKModule.swift` (nodes in `SDKNodes.swift`) in `Modules/External/TestModules`, `Packages/ModuleSDK/Tests/FlowModuleSDKTests/SampleModule.swift` (nodes in `SampleNodes.swift`), and `SDK/rust/example` (the Rust SDK; nodes in `nodes.rs`). For the inputs defined below, the examples may differ only by capability: the `uses` they are built with, and what Flow offers. An example may also do things not defined here (other URLs, codecs, first packet bytes, build options, registrations that are refused) to test the edges of the ABI, but must not change a result defined here. `flow-module test --spec` runs the scenarios in `scenarios/` marked `"spec": true` against the dylib examples through Flow's loader; the others are general scenarios that every module must pass.

## Modules

| Item | Value |
| --- | --- |
| id | Each example's own (`com.example.synthetic`, `com.example.sdk`, `com.example.sample`, `com.example.rust`). Component ids and Property names are this literal plus `.<name>`, not taken from `module_id`, so changing the manifest's id tests the prefix rule |
| `uses` | The capabilities of the components and Property it is built with, and `x-unknown-to-flow` |
| Entry point | Returns `FLOW_ERROR_INCOMPATIBLE`, "Flow lacks media.demuxer", where Flow lacks `media.demuxer` |
| `activate` | Logs "synthetic module activated" (default level), then registers the components, Property, and node types below in order. The module keeps and releases each factory, node type, and node that is refused |

| Name | Component |
| --- | --- |
| `source` | Media source, schemes `test` and `TEST2` |
| `demuxer` | Demuxer |
| `video`, `audio`, `subtitle` | Video, audio, and subtitle decoders |
| `strength` | Property (`vocabulary.property`): double, default 40, 0 to 100, savable, summary "Strength of the example's nodes, 0 ... 100 (clamped)." |
| `inversion` | Node type (`node.type`), see [Nodes](#nodes) |
| `frame-inversion`, `frame-blend` | Frame Graph node types (`node.type`, `frame.node`), see [Nodes](#nodes) |
| `invert`, `probe`, `sampler`, `broken` | Display Graph nodes (`metal4`; `sampler` is a sampler, `display.sampler.metal4`) |

## Media

| URL | Content |
| --- | --- |
| `test://media` | `FLOWTEST` and the number of packets per track, 4: 9 bytes in all |
| `test://long` | 25 packets per track |
| `test://static` | 255 packets per track, which share one buffer and `FlowRef`. Only demuxing is defined, not what decoding gives |
| `test://broken` | The 3rd packet read fails with "broken stream" |
| `test://opener` | The demuxer opens `test://media` (counts `opened` once it read the header) and `test://fail` (counts `open_failed`, keeps the message as `open_failure`) through the opener |
| `test://fail` | Opening fails with "cannot open test://fail" |
| `test://other` | `NOTFLOW!` and 4: `probe` returns unsupported, `make` fails with "not synthetic media" |

- **Source**: seekable, length 9. After a cancel, reading fails with "cancelled"; a negative offset fails with "negative offset".
- **Tracks**: each 1 second long. The attachment is `font.ttf` (`font/ttf`, content `ttf`). The ASS header is `[Script Info]\nScriptType: v4.00+\n`.

| Track | Format |
| --- | --- |
| 0 | `flowtest`, tag `ftst`, profile 1, 8-bit 4:2:0, 64x48, H.273 9/16/9, full range, chroma location 2, HDR (primaries 0.708 0.292, 0.170 0.797, 0.131 0.046, 0.3127 0.3290; 0.005 to 1000 nits; MaxCLL 1000; MaxFALL 400), rotation 90, mirrored, PAR 4:3, 25 fps, reorder depth 1, extradata `1 2 3 4`; default track, `en`, "Synthetic" |
| 1 | `flowtest-pcm`, 48 kHz, 2 channels, mask 3, block align 8, extradata `1 2 3 4` |
| 2 | `flowtest-ass`, 640x480, extradata is the ASS header |

- **Packets**: in turn from tracks 0, 1, and 2, skipping tracks not enabled. Packet `i` of a track is `i track 0 0` and 8 bytes of padding, pts = dts = i/25 s, duration 1/25 s, a keyframe; the first audio packet has a start trim of 2. Releasing the owner counts `packet_release`. Seeking to `t` goes to packet floor(t * 25) of each track, and fails with "seek past the end" if that exceeds the number of packets.
- **Decoders**: a packet whose first byte is `E` fails with "corrupt packet" in each. For the video decoder, `N`, `P`, `F`, `W`, and `M` are reserved for extensions.

| Decoder | Behavior |
| --- | --- |
| `video` | Supports `flowtest` and `flowtest-bad`, else "only flowtest". Without NV12 in `accepting`, it supports nothing and `make` fails, both with "NV12 is not accepted". Outputs NV12 (BGRA for `flowtest-bad`, which Flow refuses), native, delay 1. `R` fails with `FLOW_ERROR_RESET_REQUIRED`, "lost the session". A discardable packet gives no output. Any other packet, except the reserved first bytes, gives an IOSurface-backed NV12 frame of the format's size, whose plane 0 starts with the packet's first byte. The decoder holds the frame until the next packet or drain, and retains the packet's owner meanwhile. The frame has the packet's pts, duration, and generation, H.273 9/16/9, full range, chroma location 2, rotation 90, mirrored, and PAR 4:3. A flush drops it |
| `audio` | Supports `flowtest-pcm`, else "only flowtest-pcm". Outputs 1 to 8 channels, else "1 to 8 channels". Each packet gives (4 - trim) frames of the value first byte / 255, with its pts. Drain writes one frame of 0 without a pts. Passthrough: 192 kHz, 2 channels, `eac3` for `eac3`; none for others |
| `subtitle` | Supports `flowtest-ass` (ASS, with the header) and `flowtest-bitmap` (bitmap), else "only flowtest-ass and flowtest-bitmap". An ASS event has the pts and duration, and the line "0,0,Default,,0,0,0,,Synthetic". A bitmap event has the pts and no duration, a 640x480 canvas, and one 2x2 rectangle at (10, 20) with stride 8 and the pixels `255 255 255 255 0 0 0 255` and `0 0 0 255 255 255 255 255` |

## Nodes

| Node | Descriptor | Behavior |
| --- | --- | --- |
| `invert` | `{"hook": "main", "isPointwise": true}` | configure: fails with "no Invert.metallib" if the resources lack `Invert.metallib`, else the output equals the input. prepare: builds a pipeline of its `flow_invert` (as in `Modules/Metal/Shaders/Invert.metal`); another device afterwards fails with "made for another device". encode: one dispatch; the dylib examples do not allocate |
| `probe` | `{"hook": "scaled", "readsInput": false, "colorSpace": "linearRGB", "qualityLevels": 2, "properties": ["com.example.strength"], "bindings": ["MAIN", "NATIVE"], "savedTexture": "PROBE"}` | configure: the output is 2W x H, `rgba16Float`, offset (0.25, -0.5); the scratch textures are W/4 x H/4 `r16Float` and W x H `rgba32Float`. prepare: makes a residency set. encode: writes `FlowFrameInfo` into the uniforms and records the pass, without calling Metal; the dylib examples do not allocate |
| `sampler` | `{"hook": "scaled", "isSampler": true}` | configure: as `invert`. prepare: returns `flow_invert_sample` of `Invert.metallib` (as in `Modules/External/TestModules/InvertSample.metal`); another device afterwards fails with "made for another device". encode: writes float4 (1, 1, 1, 1) at the start of the uniforms; the dylib examples do not allocate |
| `broken` | `{"hook": "main"}` | configure: the output equals the input. prepare: fails with "broken on purpose" |

A failing `configure` means the node is not in this plan; it is not an error. The general scenario `nodes` still prepares such a node, and `encode` does not run it. A scenario fails only if `configure` returns a value outside the ABI, or an output for which Flow would leave the node out (its channels, or from `scale` on its size or offset). `nodes` gives `configure` bindings that all have the input's spec, and runs `make` with every option of a Display Graph node type (the combinations of its choice and boolean parameters; over 64, each value once); combinations other than the defaults may fail.

Node type `inversion`: title "Inversion", Display, parameters `passes` (integer, 1 to 3, default 1) and `label` (choice of `a` and `b`, default `a`). `make` adds `passes` nodes like `invert` (id `<id>.inversion`). `update` keeps the nodes if their number equals the new `passes`.

Node type `frame-inversion`: title "Frame Inversion", Frame, no parameters. `make` adds one Frame Graph node `<id>.frame-invert` (`frame.node.metal4`), which reads the layouts NV12 and P010, in that order. prepare: builds a pipeline of `flow_invert` (as `invert`, failing for another device); the output equals the input. encode: one dispatch per plane.

Node type `frame-blend`: title "Frame Blend", Frame, no parameters. `make` adds one Frame Graph node `<id>.frame-blend` (`frame.node.metal4`, `frame.node.window`), which reads the layouts NV12 and P010, in that order, and one frame after the current one, and passes input frames on. Where Flow lacks `frame.node.window`, `make` fails with `FLOW_ERROR_INCOMPATIBLE`, "Flow lacks frame.node.window", and the node is destroyed. prepare: builds a pipeline of `flow_blend` of `Invert.metallib` (as in `Modules/Metal/Shaders/Blend.metal`; another device as for `invert`); the output is the input at twice the frame rate, and an unknown one fails with "unknown frame rate". encode: one dispatch per plane, which mixes the current frame and the next by `position`.

The general scenario `frame-encode` runs 4 frames of 64x64 at 24 fps through each Frame Graph node type's nodes, so that Flow also asks an interpolator for outputs between two frames.

## Observations

The dylib examples export the C functions below. `SampleModule` runs inside `TestHost` and instead logs at the info level what the tests need: a count as its name, a value or text as "name value".

| Function | Returns |
| --- | --- |
| `int64_t flow_test_counter(const char *name)` | A count or value; 0 if not recorded |
| `const char *flow_test_text(const char *name)` | A text; empty if not recorded |
| `int32_t flow_test_register_again(void)` | The result of registering the demuxer `<id>.late` through the registry of the last activation |
| `int32_t flow_test_register_node_again(void)` | The same for registering the probe as `<id>.late` |

| Counter | Meaning |
| --- | --- |
| `entry`, `activate`, `deactivate` | Calls |
| `host_capabilities` | Number of Flow's capabilities |
| `register_<name>` | The result of registering that component, Property, or node type (`FLOW_OK` or an error code), with `-` in the name written as `_` |
| `factory_destroy`, `source_destroy`, `demuxer_destroy`, `video_destroy`, `audio_destroy`, `subtitle_destroy`, `node_destroy` (Frame Graph nodes too), `inversion_destroy`, `frame_inversion_destroy`, `frame_blend_destroy`, `module_destroy` | Destroys |
| `node_destroy_off_main` | Node destroys off the main thread |
| `used_after_destroy` | Calls after `FlowModule.destroy`, including a second destroy |
| `packet_release`, `source_cancel`, `demuxer_cancel`, `enabled_tracks`, `video_flush`, `background` | Times each happened (`background`: a background `make`) |
| `held_frames` | `held_frames` of the last video `make` |
| `opened`, `open_failed` | See `test://opener` |
| `invert_prepare`, `invert_encode`, `sampler_prepare`, `sampler_encode`, `broken_prepare`, `probe_configure`, `probe_prepare`, `probe_encode`, `inversion_make`, `inversion_update`, `frame_inversion_make`, `frame_invert_prepare`, `frame_invert_encode`, `frame_blend_make`, `frame_blend_prepare`, `frame_blend_encode` | Calls |
| `inversion_passes` | `passes` of the last `make` |
| `probe_quality` | The last `set_quality` |
| `probe_spec_width`, `probe_spec_height`, `probe_spec_format`, `probe_spec_offset_y` | The input of the last configure (the format as `FLOW_TEXTURE_FORMAT_*`) |
| `probe_textures` | 1 if no texture of the last encode was NULL |
| `probe_bindings`, `probe_binding_offset_y`, `probe_binding_multiplier` | Number of bindings; offset y and multiplier of the 2nd |
| `probe_input_offset_x`, `probe_input_multiplier`, `probe_headroom` | Offset x and multiplier of the input, and the headroom |
| `probe_uniforms`, `probe_frame_info_length` | Lengths of the uniforms and of `FlowFrameInfo` |
| `probe_frame` | `FlowFrameInfo.frame` as written into the uniforms |
| `probe_scratch` | Number of scratch textures * 1000 plus the width of the last |
| `frame_blend_window`, `frame_blend_position`, `frame_blend_index_step` | Frames in the window of the last encode, its position, and the next frame's index less the current one's |

Fractions are multiplied by 1000 and rounded.

| Text | Meaning |
| --- | --- |
| `module_id` | `FlowHost.module_id` |
| `storage`, `library` | `storage_directory`, and `Invert.metallib` in `resources_directory`; empty if that failed |
| `register_failure` | The message of the last registration that failed |
| `open_failure` | See `test://opener` |
| `probe_context` | The context of the last configure: as received in examples that do not parse JSON, else the values read |
