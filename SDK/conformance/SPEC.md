# Conformance 規格

各語言的標準範例模組：`Modules/External/TestModules` 的 `SyntheticModule.c`（節點在 `SyntheticNode.m`）、`SDKModule.swift`（節點在 `SDKNodes.swift`）、`Packages/ModuleSDK/Tests/FlowModuleSDKTests/SampleModule.swift`（節點在 `SampleNodes.swift`），與 `SDK/rust/example`（Rust SDK，節點在 `nodes.rs`）。以下定義的輸入，各範例的行為只因 capability（建置時的 `uses` 與 Flow 提供的）而異；範例可另做此處未定義的事（其他 URL、codec、packet 首位元組、編譯選項、會被拒的註冊）以測 ABI 邊界，但不改變此處定義的結果。`scenarios/` 中標 `"spec": true` 的情境以 `flow-module test --spec` 經 Flow 的載入器檢查 dylib 範例；其餘為任何模組皆應通過的通用情境。

## 模組

| 項目 | 值 |
| --- | --- |
| id | 各範例自訂（`com.example.synthetic`、`com.example.sdk`、`com.example.sample`、`com.example.rust`）；元件 id 與 Property 名稱為此字面值加 `.<名稱>`，不取自 `module_id`，故改 manifest 的 id 即測前綴規則 |
| `uses` | 建置時的元件與 Property 的 capability，及 `x-unknown-to-flow` |
| 入口 | Flow 缺 `media.demuxer` 時回 `FLOW_ERROR_INCOMPATIBLE`「Flow lacks media.demuxer」 |
| `activate` | log「synthetic module activated」（default），依序註冊下表的元件、Property 與節點類型；被拒的 factory、節點類型與節點由模組保留並釋放 |

| 名稱 | 元件 |
| --- | --- |
| `source` | media source，scheme `test`、`TEST2` |
| `demuxer` | demuxer |
| `video`、`audio`、`subtitle` | 影像、音訊、字幕 decoder |
| `strength` | Property（`vocabulary.property`）：double，預設 40，0–100，可保存，summary「Strength of the example's nodes, 0 ... 100 (clamped).」 |
| `inversion` | 節點類型（`node.type`），見[節點](#節點) |
| `frame-inversion` | Frame Graph 的節點類型（`node.type`、`frame.node`），見[節點](#節點) |
| `invert`、`probe`、`sampler`、`broken` | Display Graph 節點（`metal4`；`sampler` 為 sampler，`display.sampler.metal4`） |

## 媒體

| URL | 內容 |
| --- | --- |
| `test://media` | `FLOWTEST` 加每軌 packet 數 4，共 9 bytes |
| `test://long` | 每軌 25 個 packet |
| `test://static` | 每軌 255 個 packet，共用同一 buffer 與 `FlowRef`；只定義 demux，不定義解碼結果 |
| `test://broken` | 第 3 次讀 packet 失敗「broken stream」 |
| `test://opener` | demuxer 經 opener 開 `test://media`（讀到 header 計 `opened`）與 `test://fail`（計 `open_failed`，訊息存 `open_failure`） |
| `test://fail` | 開啟失敗「cannot open test://fail」 |
| `test://other` | `NOTFLOW!` 加 4：probe 為 unsupported，make 失敗「not synthetic media」 |

- **來源**：可 seek，長 9；取消後讀取失敗「cancelled」，負的 offset 失敗「negative offset」。
- **軌**：皆長 1 秒；附件 `font.ttf`（`font/ttf`，`ttf`）。ASS header 為 `[Script Info]\nScriptType: v4.00+\n`。

| 軌 | 格式 |
| --- | --- |
| 0 | `flowtest`，tag `ftst`，profile 1，8-bit 4:2:0，64×48，H.273 9／16／9，full range，色度位置 2，HDR（primaries 0.708 0.292、0.170 0.797、0.131 0.046、0.3127 0.3290，0.005–1000 nits，MaxCLL 1000，MaxFALL 400），旋轉 90、鏡像、PAR 4:3，25 fps，reorder 1，extradata `1 2 3 4`；預設軌，`en`，「Synthetic」 |
| 1 | `flowtest-pcm`，48 kHz，2 聲道，mask 3，block align 8，extradata `1 2 3 4` |
| 2 | `flowtest-ass`，640×480，extradata 為 ASS header |

- **Packet**：依序輪流 0、1、2 軌，略過未啟用者；某軌第 i 個為 `i track 0 0` 加 8 bytes padding，pts＝dts＝i／25 秒，長 1／25 秒，keyframe，音訊第一個 trim 2；owner 釋放計 `packet_release`。seek 到各軌第 ⌊t × 25⌋ 個，超過 packet 數失敗「seek past the end」。
- **Decoder**：packet 首位元組 `E` 皆失敗「corrupt packet」；`N`、`P` 保留給延伸。

| Decoder | 行為 |
| --- | --- |
| `video` | 支援 `flowtest`、`flowtest-bad`，否則「only flowtest」；`accepting` 無 NV12 時不支援、make 失敗，皆「NV12 is not accepted」。輸出 NV12（`flowtest-bad` 為 BGRA，Flow 拒絕），native，delay 1。`R` 失敗 `FLOW_ERROR_RESET_REQUIRED`「lost the session」；discardable 不輸出；`N`、`P` 以外為格式大小的 IOSurface NV12，plane 0 首位元組為 packet 的首位元組，保留到下一個 packet 或 drain 才推出（期間 retain owner），帶 packet 的 pts、長度與 generation，H.273 9／16／9、full range、色度位置 2、旋轉 90、鏡像、PAR 4:3；flush 丟棄 |
| `audio` | 支援 `flowtest-pcm`，否則「only flowtest-pcm」；輸出 1–8 聲道，否則「1 to 8 channels」；每 packet（4 − trim）幀、值為首位元組／255，帶 pts；drain 寫一幀 0、無 pts；passthrough：`eac3` 為 192 kHz 2 聲道 `eac3`，其餘無 |
| `subtitle` | 支援 `flowtest-ass`（ASS，附 header）與 `flowtest-bitmap`（點陣），否則「only flowtest-ass and flowtest-bitmap」；ASS 事件帶 pts、長度，行為「0,0,Default,,0,0,0,,Synthetic」；點陣事件帶 pts、無長度，畫布 640×480，一個 (10, 20) 2×2、stride 8 的矩形，像素 `255 255 255 255 0 0 0 255` 與 `0 0 0 255 255 255 255 255` |

## 節點

| 節點 | descriptor | 行為 |
| --- | --- | --- |
| `invert` | `{"hook": "main", "isPointwise": true}` | configure：resources 沒有 `Invert.metallib` 時失敗「no Invert.metallib」，否則輸出同輸入；prepare：以其 `flow_invert`（同 `Modules/Metal/Shaders/Invert.metal`）建 pipeline，之後換 device 失敗「made for another device」；encode：一次 dispatch，dylib 範例不配置 |
| `probe` | `{"hook": "scaled", "readsInput": false, "colorSpace": "linearRGB", "qualityLevels": 2, "properties": ["com.example.strength"], "bindings": ["MAIN", "NATIVE"], "savedTexture": "PROBE"}` | configure：輸出 2W×H、`rgba16Float`、offset (0.25, −0.5)，scratch 為 W/4×H/4 `r16Float` 與 W×H `rgba32Float`；prepare：建 residency set；encode：把 `FlowFrameInfo` 寫進 uniforms，記錄 pass，不呼叫 Metal，dylib 範例不配置 |
| `sampler` | `{"hook": "scaled", "isSampler": true}` | configure 同 `invert`；prepare：交出 `Invert.metallib` 的 `flow_invert_sample`（同 `Modules/External/TestModules/InvertSample.metal`），之後換 device 失敗「made for another device」；encode：uniforms 開頭寫 float4 (1, 1, 1, 1)，dylib 範例不配置 |
| `broken` | `{"hook": "main"}` | configure：輸出同輸入；prepare 失敗「broken on purpose」 |

`configure` 失敗表示節點不在這個 plan 內，不是錯誤：通用情境 `nodes` 仍 `prepare` 它，`encode` 不執行它；回傳 ABI 以外的值，或 Flow 會因而略過節點的輸出（通道，或 `scale` 起的尺寸與 offset）才不通過。`nodes` 給 `configure` 的 `bindings` 皆與輸入同規格，並以節點類型的每種選項（choice 與布林參數的組合）`make`，預設值以外的組合可失敗。

節點類型 `inversion`：title「Inversion」，Display，參數 `passes`（integer，1–3，預設 1）與 `label`（choice `a`、`b`，預設 `a`）；`make` 交出 `passes` 個同 `invert` 的節點（id `<id>.inversion`），`update` 在節點數等於新的 `passes` 時沿用。

節點類型 `frame-inversion`：title「Frame Inversion」，Frame，無參數；`make` 交出一個 Frame Graph 節點 `<id>.frame-invert`（`frame.node.metal4`）：排列依序為 NV12、P010；prepare：以 `flow_invert` 建 pipeline（同 `invert`，換 device 失敗），輸出同輸入；encode：每個平面一次 dispatch。

## 觀測

dylib 範例匯出下列 C 函式；`SampleModule` 在 `TestHost` 內執行，改以 info log 記錄測試所需者（計數為名稱，值與文字為「名稱 值」）。

| 函式 | 回傳 |
| --- | --- |
| `int64_t flow_test_counter(const char *name)` | 計數或值，未記錄者為 0 |
| `const char *flow_test_text(const char *name)` | 文字，未記錄者為空字串 |
| `int32_t flow_test_register_again(void)` | 經最後一次 activate 的 registry 註冊 demuxer `<id>.late` 的結果 |
| `int32_t flow_test_register_node_again(void)` | 同上，註冊 probe 為 `<id>.late` |

| 計數 | 意義 |
| --- | --- |
| `entry`、`activate`、`deactivate` | 呼叫次數 |
| `host_capabilities` | Flow 的 capability 數 |
| `register_<名稱>` | 該元件、Property 或節點類型註冊的結果（`FLOW_OK` 或錯誤碼） |
| `factory_destroy`、`source_destroy`、`demuxer_destroy`、`video_destroy`、`audio_destroy`、`subtitle_destroy`、`node_destroy`（含 Frame Graph 節點）、`inversion_destroy`、`frame_inversion_destroy`、`module_destroy` | destroy 次數 |
| `node_destroy_off_main` | 不在主執行緒的節點 destroy |
| `used_after_destroy` | `FlowModule.destroy` 之後的呼叫（含再次 destroy） |
| `packet_release`、`source_cancel`、`demuxer_cancel`、`enabled_tracks`、`video_flush`、`background` | 次數（`background` 為背景 make） |
| `held_frames` | 最後一次 video make 的 `held_frames` |
| `opened`、`open_failed` | 見 `test://opener` |
| `invert_prepare`、`invert_encode`、`sampler_prepare`、`sampler_encode`、`broken_prepare`、`probe_configure`、`probe_prepare`、`probe_encode`、`inversion_make`、`inversion_update`、`frame_inversion_make`、`frame_invert_prepare`、`frame_invert_encode` | 呼叫次數 |
| `inversion_passes` | 最後一次 `make` 的 `passes` |
| `probe_quality` | 最後的 `set_quality` |
| `probe_spec_width`、`probe_spec_height`、`probe_spec_format`、`probe_spec_offset_y` | 最後一次 configure 的輸入（format 為 `FLOW_TEXTURE_FORMAT_*`） |
| `probe_textures` | 最後一次 encode 的紋理皆非 NULL 為 1 |
| `probe_bindings`、`probe_binding_offset_y`、`probe_binding_multiplier` | binding 數，第 2 個 binding 的 offset y 與 multiplier |
| `probe_input_offset_x`、`probe_input_multiplier`、`probe_headroom` | 輸入的 offset x、multiplier 與 headroom |
| `probe_uniforms`、`probe_frame_info_length` | uniforms 與 `FlowFrameInfo` 的長度 |
| `probe_frame` | 寫進 uniforms 的 `FlowFrameInfo.frame` |
| `probe_scratch` | scratch 數 × 1000 加最後一個的寬 |

小數 × 1000 四捨五入。

| 文字 | 意義 |
| --- | --- |
| `module_id` | `FlowHost.module_id` |
| `storage`、`library` | `storage_directory`、`resources_directory` 下的 `Invert.metallib`；失敗時為空 |
| `register_failure` | 最後一次失敗的註冊的訊息 |
| `open_failure` | 見 `test://opener` |
| `probe_context` | 最後一次 configure 的 context：不解析 JSON 的範例為原文，其餘為讀出的值 |
