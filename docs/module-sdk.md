# 模組開發

> 用 Swift、Rust、C 或 C++ 為 Flow 寫第三方模組，加入新的來源、容器格式、解碼器或影像處理。

模組是一個 dylib，Flow 啟動時載入它，它再向 Flow 註冊元件，例如讀取 `smb://` 的 media source、某種編碼的解碼器，或放大畫面的 Display Graph 節點。Swift 用 SDK `FlowModuleSDK`，Rust 用 crate `flow-module-sdk`，C 與 C++ 直接用 C ABI `flow_module.h`；命令列工具 `flow-module` 建立專案、建置、檢查並打包成 `.flowmodule`。

**注意**：ABI 0 為預覽，任何版本都可能變更（見[版本](#版本)）。

## 快速開始

需要 Apple Silicon、macOS 26 以上與 Swift 6.2 以上（Xcode 或 Command Line Tools）；Rust 需 1.85 以上，C++ 需 CMake 3.24 以上；[Display Graph 節點](#display-graph-節點)的 shader 另需 Xcode 與 Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`）。

```sh
brew install xlanstar/tap/flow-module   # 見 installation.md#flow-module
flow-module init --id com.example.hello hello
cd hello
swift test           # 單元測試，以假的 Flow 執行
flow-module build    # 建置並打包為 .build/flow-module/com.example.hello-0.1.0.flowmodule
flow-module test     # 以 Flow 的載入器檢查它
flow-module run      # 開一個新的 Flow 載入它
```

`init` 印出所選語言的下一步。各語言：

| 語言 | `init` | 單元測試 | 專案 |
| --- | --- | --- | --- |
| Swift | `flow-module init --id <id> <資料夾>` | `swift test` | SwiftPM，依賴 [`flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) 的 `FlowModuleSDK` |
| Rust | `--lang rust` | `cargo test` | Cargo，依賴 crate `flow-module-sdk` |
| C | `--lang c` | `swift test` | SwiftPM 的 C target，測試以 Swift 的 `FlowModuleSDKTesting` 撰寫 |
| C++ | `--lang cpp` | `flow-module build` 後 `ctest --test-dir .build/cmake` | CMake，以 FetchContent 取得 SDK 的 `FlowModule::ABI` |

`build`、`test`、`run` 四種語言相同。

- `--id` 為反向 DNS，不可用 `dev.lanstar.flow.` 開頭；`--name` 為 Flow 顯示的名稱，預設為資料夾名稱的各字首大寫。
- 專案以資料夾名稱命名（`hello` 的模組型別為 `HelloModule`，Rust crate 為 `hello`）；不覆寫已有的檔案。
- `--sdk <Flow 的 checkout>` 改用 checkout 中的 SDK，供 SDK 尚未發布新版時使用（見[常見問題](#常見問題)）。

## 概念

- **模組**：一個 dylib 與它的 [manifest](#manifest)，打包為 [`.flowmodule`](#flowmodule)。dylib 匯出入口 `flow_module_v0`（0 為 ABI 版本），Flow 在主執行緒呼叫它一次，取得模組。
- **元件**：模組在 `activate` 註冊的 media source、demuxer、影像／音訊／字幕 decoder 與 Display Graph 節點。Flow 有多個實作可選時依偏好順序逐一嘗試，外部模組預設排在內建模組之後（見 manifest 的 `placement`）；`make`、`open` 失敗時改試下一個。
- **Property**：模組也可登記自己的 Property（capability `vocabulary.property`），如節點的強度或開關：名稱同元件 id 的規則，可寫在 `settings.json`（`savable`）、經 MCP 與 `input.conf` 設定，停用時撤銷。Swift 為 `components.register(PropertyDescriptor(name:kind:savable:summary:))`，Rust 為 `components.register_property(PropertyDescriptor { .. })`，C 為 `register_property` 的 JSON（見 `flow_module.h`）；型別為 bool、int、double（可設範圍，超出時取最近的值）、string 與 choice。
- **節點類型**：使用者在清單 `render.display-nodes` 加入、各帶參數的節點（如一個 shader 加上它的設定），見[節點類型](#節點類型)。
- **Capability 與 `uses`**：每種元件屬於一個 capability（如 `media.source`、`video.decoder`）。註冊 Flow 或模組的 `uses` 缺少的 capability 會失敗，訊息說明是哪一邊缺。Swift 的 `uses` 與 Rust 的 `USES` 預設為 SDK 支援的全部，要排除某些或加上 `x-` capability 時才覆寫；C 與 C++ 在 `FlowModule.uses` 列出。
- **元件 id**：模組 id（manifest 的 `id`）加 `.` 與名稱，如 `com.example.hello.source`，否則註冊失敗。Swift 以 `host.componentID("source")`、Rust 以 `host.component_id("source")` 組成，C 為 `FlowHost.module_id` 加名稱。
- **執行緒**：元件的方法在 Flow 的背景執行緒呼叫，可阻塞；只有 `cancel` 可能來自任何執行緒，用來讓阻塞中的呼叫盡快返回。節點的規則見 [Display Graph 節點](#display-graph-節點)。各方法的細節寫在 SDK 的文件註解與 `flow_module.h`。
- **生命週期**：每次啟用時呼叫 `activate`，停用時呼叫 `deactivate`，Flow 自動撤銷註冊；解除安裝或更新時，Flow 放開所有元件後呼叫模組的 `destroy`。dylib 不會卸載。
- **錯誤與 log**：錯誤以 `訊息 (代碼)` 顯示，代碼為小寫的 `FLOW_ERROR_*` 名稱，如 `Flow lacks media.demuxer (incompatible)`。模組寫的 log 以 `log stream --level info --predicate 'subsystem == "Flow" && category == "com.example.hello"'` 查看。
- **資料**：模組專屬的資料夾為 `storageDirectory()`（C 為 `FlowHost.storage_directory`）；`.flowmodule` 的 `Contents/Resources/`（如 metallib）為 `resourcesDirectory()`。

## 寫一個模組

以下模組讓 Flow 能開啟 `hello://` 網址，內容為 `hello` 五個 byte。

### Swift

```swift
import FlowModuleSDK
import Foundation

// Flow 找的入口；名稱裡的 0 是 ABI 版本。
@_cdecl("flow_module_v0")
public func flowModuleV0(host: UnsafeRawPointer?, module: UnsafeMutableRawPointer?, error: UnsafeMutableRawPointer?) -> Int32 {
    FlowModuleSDK.entry(HelloModule.self, host: host, module: module, error: error)
}

final class HelloModule: FlowModule {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        try components.register(HelloSourceFactory(id: host.componentID("source")))
    }
}

struct HelloSourceFactory: MediaSourceFactory {
    let id: String
    let schemes: Set<String> = ["hello"]

    func open(_ url: URL) throws -> HelloSource {
        HelloSource(url: url)
    }
}

struct HelloSource: MediaSource {
    let url: URL
    let bytes = Array("hello".utf8)

    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0, offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }
}
```

| capability | 註冊 | 誰呼叫、在哪 |
| --- | --- | --- |
| `.mediaSource` | `MediaSourceFactory` → `MediaSource` | 依 URL scheme 選用；`open`、`read` 可阻塞於 I/O |
| `.mediaDemuxer` | `DemuxerFactory` → `Demuxer` | `probe` 分數最高者；之後的呼叫都在同一條背景執行緒 |
| `.videoDecoder` | `VideoDecoderFactory` → `VideoDecoder` | 依 `support` 選用；幀須為 IOSurface-backed 的 `CVPixelBuffer`，交給 `FrameSink` |
| `.audioDecoder` | `AudioDecoderFactory` → `AudioDecoder` | 依 `support` 選用；PCM 寫入 `PCMSink` |
| `.subtitleDecoder` | `SubtitleDecoderFactory` → `SubtitleDecoder` | 依 `support` 選用；事件寫入 `SubtitleEventSink` |
| `.displayNode`、`.displayNodeMetal4` | `Metal4ShaderNode` | 見 [Display Graph 節點](#display-graph-節點) |
| `.displayNode`、`.displaySamplerMetal4` | `Metal4SamplerNode` | 見 [Sampler](#sampler) |
| `.nodeType`（Frame Graph 另需 `.frameNode`、`.frameNodeMetal4`） | `NodeType` | 見[節點類型](#節點類型) |

- `init` 的 `Package.swift` 以 `moduleAliases: ["FlowModuleSDK": "FlowModuleSDK_<id>"]` 把 SDK 改名（id 的 `.` 改為 `_`、`-` 改為 `__`）：每個 Swift 模組都帶一份 SDK，名稱相同時 Flow 載入多個模組會有同名的 ObjC 類別，啟用也較慢。原始碼仍 `import FlowModuleSDK`；不是 `init` 建立的專案自行補上，id 改了不必跟著改。
- 入口在主執行緒以 `init(host:)` 建立模組；要拒絕載入（如缺少需要的 capability，可查 `host.capabilities`）就拋 `ModuleError(.incompatible, …)`。
- 拋 `ModuleError` 可指定代碼（如 `.resetRequired`），其他 error 一律為 `.failed`，訊息為其描述；`host.log(.info, "…")` 寫入 Flow 的 log。
- `host.storageDirectory()`、`host.resourcesDirectory()` 見[概念](#概念)；不要用 `Bundle.module`，Flow 中解析不到。
- **Packet 的記憶體**：decoder 收到的 `packet.bytes` 只在 `decode` 期間有效，之後還要用就對 `packet.owner` 呼叫 `retain()`，用完 `release()`。demuxer 交出的 packet 指向自己的 buffer 時，以 `host.makeReference(to:)` 包住持有 buffer 的物件作為 `owner`，Flow 用完會釋放。

### Rust

crate `flow-module-sdk` 的 trait 對應 Swift 的協定，命名依 Rust 慣例（`MediaSourceFactory`、`register_media_source`、`PcmFormat`）；API 文件以 `cargo doc -p flow-module-sdk --features flow-module-sdk/testing --open` 開啟。

```rust
use flow_module_sdk::*;

// 匯出 Flow 找的入口 flow_module_v0。
flow_module!(HelloModule);

pub struct HelloModule {
    host: ModuleHost,
}

impl FlowModule for HelloModule {
    fn new(host: ModuleHost) -> Result<Self, ModuleError> {
        Ok(Self { host })
    }

    fn activate(&mut self, components: &ComponentRegistry) -> Result<(), ModuleError> {
        components.register_media_source(HelloSourceFactory { id: self.host.component_id("source") })
    }
}

struct HelloSourceFactory {
    id: String,
}

impl MediaSourceFactory for HelloSourceFactory {
    type Product = HelloSource;

    fn id(&self) -> &str {
        &self.id
    }

    fn schemes(&self) -> &[&str] {
        &["hello"]
    }

    fn open(&self, _url: &str) -> Result<HelloSource, ModuleError> {
        Ok(HelloSource)
    }
}

struct HelloSource;

impl MediaSource for HelloSource {
    fn is_seekable(&self) -> bool {
        true
    }

    fn length(&self) -> Option<i64> {
        Some(5)
    }

    fn read(&self, buffer: &mut [u8], offset: i64) -> Result<usize, ModuleError> {
        let rest = usize::try_from(offset).ok().and_then(|offset| b"hello".get(offset..)).unwrap_or_default();
        let count = rest.len().min(buffer.len());
        buffer[..count].copy_from_slice(&rest[..count]);
        Ok(count)
    }
}
```

- **錯誤**：回傳 `ModuleError`（如 `ErrorCode::RESET_REQUIRED`）；其他 `std::error::Error`（含 Metal 回傳的 `NSError`）以 `?` 轉為 `ErrorCode::FAILED`。`ModuleError` 本身不是 `std::error::Error`，在回傳 `Box<dyn Error>` 的函式中以 `.map_err(|error| error.to_string())` 轉換。
- **Panic**：callback 中的 panic 不會越過邊界，該呼叫以 `ErrorCode::FAILED` 失敗；不可設 `panic = "abort"`，否則 panic 直接結束 Flow。
- **執行緒**：factory、media source 與節點須為 `Send + Sync`，factory 建立的物件須為 `Send`，其方法同一時間只有一個呼叫；demuxer 要從其他執行緒中止阻塞的讀取時實作 `canceller`。
- **Flow 的物件**：Flow 傳入的 `HostMediaSource`、`MediaOpener`、`FrameSink` 在其 demuxer 或 decoder 釋放前有效，之後 `read`、`open` 以 `ErrorCode::REVOKED` 失敗，其餘不做事；`MediaOpener` 開啟的 source 有效到 drop 為止；`PcmSink` 只借給 `decode` 與 `drain`。
- **Packet**：demuxer 以 `host.share_bytes(data)` 與 `Packet::new` 交出 packet，Flow 用完即釋放 `data`；decoder 要在 `decode` 之後使用 bytes 時呼叫 `packet.retain_bytes()`。`share_bytes`、`make_reference` 只能在 Flow 的呼叫中使用，否則 panic；在模組自己的執行緒上改用 `unsafe` 的 `share_bytes_unchecked`、`make_reference_unchecked`，並確保 Flow 仍持有模組的物件。
- **畫面**：`PixelBuffer` 依 CF 規則持有 `CVPixelBuffer`（`from_create_rule`、`from_get_rule`）。

### C

規則寫在 `flow_module.h` 開頭的註解：每個 struct 以 `size` 開頭，設為 `sizeof`；Flow 呼叫的函式指標放在 vtable，`ctx` 原樣傳回；不實作的選用函式為 `NULL`；以 typedef 名稱（`FlowHost`）引用 struct，不寫 `struct FlowHost`（tag 帶 layout 修訂號，如 `FlowHost_r1`，Swift 的診斷與除錯器也顯示它）。C++ 寫法相同，例外不可越過邊界，在 Flow 呼叫的每個函式中攔截。

```c
#include <flow_module.h>
#include <string.h>

static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_MEDIA_SOURCE)};
static const char hello[] = "hello";

static FlowStr source_url(void *ctx) {
    (void)ctx;
    return FLOW_STR("hello://");
}

static uint8_t source_is_seekable(void *ctx) {
    (void)ctx;
    return 1;
}

static int64_t source_length(void *ctx) {
    (void)ctx;
    return sizeof hello - 1;
}

static int64_t source_read(void *ctx, void *buffer, uint64_t count, int64_t offset, FlowError *error) {
    (void)ctx, (void)error;
    if (offset < 0 || offset >= (int64_t)sizeof hello - 1) return 0;
    uint64_t rest = sizeof hello - 1 - (uint64_t)offset;
    uint64_t length = count < rest ? count : rest;
    memcpy(buffer, hello + offset, length);
    return (int64_t)length;
}

static int32_t open_hello(void *ctx, FlowStr url, FlowMediaSource *source, FlowError *error) {
    (void)ctx, (void)url, (void)error;
    *source = (FlowMediaSource){.size = sizeof *source, .url = source_url, .is_seekable = source_is_seekable,
                                .length = source_length, .read = source_read};
    return FLOW_OK;
}

static int32_t activate(void *ctx, const FlowComponentRegistry *registry, FlowError *error) {
    (void)ctx;
    static const FlowStr schemes[] = {FLOW_STR("hello")};
    FlowComponentInfo info = {.size = sizeof info, .id = FLOW_STR("com.example.hello.source"), .schemes = schemes,
                              .scheme_count = 1};
    FlowMediaSourceFactory factory = {.size = sizeof factory, .open = open_hello};
    return registry->register_media_source(registry->ctx, &info, &factory, error);
}

// Flow 找的入口；名稱裡的 0 是 ABI 版本。
int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
    (void)host, (void)error;
    module->uses = uses;
    module->use_count = sizeof uses / sizeof uses[0];
    module->activate = activate;
    return FLOW_OK;
}
```

- `FLOW_STR("…")` 是字串常值的 `FlowStr`，可作初始值或引數。
- 註冊時 Flow 複製 `info` 與 factory；factory 的 `destroy`（選用）在 Flow 不再使用它之後呼叫。
- 失敗時以 `host->error_set(host->ctx, error, FLOW_STR("…"))` 說明原因，回傳 `FLOW_ERROR_*`。

## Display Graph 節點

節點在 Flow 的 Metal 4 runtime 上處理每一幀畫面，如放大、銳化。以下為反相的節點，shader 為：

```cpp
#include <metal_stdlib>
#include "Flow/ShaderABI.h"

using namespace metal;

[[kernel]] void invert(texture2d<float> input [[texture(0)]], texture2d<float, access::write> output [[texture(1)]],
                       uint2 pixel [[thread_position_in_grid]]) {
    if (any(pixel >= uint2(output.get_width(), output.get_height()))) return;
    const float4 color = input.read(pixel);
    output.write(float4(1.0f - color.rgb, color.a), pixel);
}
```

shader 的位置與編出的 metallib 依建置系統而異，`flow-module build` 都把它放進 `.flowmodule` 的 `Contents/Resources/`；include path 皆含 SDK 附的 Shader ABI 標頭（`#include "Flow/ShaderABI.h"`）與 `Shaders/Include/`：

| 建置系統 | shader | metallib |
| --- | --- | --- |
| SwiftPM（Swift、C） | target 的 `Shaders/*.metal`，如 `Sources/Hello/Shaders/Invert.metal`，由 SDK 的 plugin `FlowMetalLibrary` 編譯（範本已接上，target 須 `exclude: ["Shaders"]`） | `<target>.metallib` |
| Cargo | 專案根目錄的 `Shaders/*.metal` | `<library>.metallib`，`<library>` 為 crate 的 lib 名稱，如 `hello` |
| CMake | 專案根目錄的 `Shaders/*.metal` | `<target>.metallib` |

Swift 與 Rust 以 `host.makeShaderLibrary(device:)`／`host.make_shader_library(device, None)` 載入唯一的 metallib（有多個時給名稱）；C 與 C++ 以 `FlowHost.resources_directory` 加檔名。

### 規則

- **三個呼叫**：`configure`（主執行緒，每次畫面組成改變）回傳輸出的規格，失敗即略過這個節點；`prepare`（Render 以外的任一執行緒，可能同時）為該 device 建立 pipeline state，同一個 device 只建一次，不可依賴 `configure`（`flow-module test` 也 `prepare` 略過的節點）；`encode`（Render 執行緒，每幀）綁定、dispatch，**不可阻塞或配置記憶體**，須寫滿 `pass.output`。
- **位置**：`hook` 為 mpv 的 hook（見 [Hook Points](architecture/rendering.md#hook-points)），其畫面即 `pass.input`；同一 hook 的節點依註冊順序執行。順序依模式而變時，依位置註冊節點，由 `configure` 決定該位置做什麼，不需要時失敗略過。
- **輸出**：`configure` 回傳的 `output` 的尺寸與格式即 `pass.output`，如放大 2 倍就回傳兩倍的尺寸；`scale` 只能是 `context.scaledSize`，之後的 hook 只能是輸入的尺寸（整個輸出畫面，含黑邊，不是 `scaledSize`）且沒有 offset，否則 Flow 略過節點；`NATIVE` 的尺寸（即來源的，除非之前的節點在 `plane(luma)` 或 `native` 改變了它，如放大 luma）為 `context.nativeSize`，不必為它綁定 `NATIVE`，否則 Flow 每幀多一個合併平面的 pass。格式（`TextureFormat`，中間紋理亦同）為 16 或 32-bit 浮點的 1、2 或 4 通道，不可少於畫面的通道，否則 Flow 略過節點：掛在 luma 平面的用 `r16Float`、chroma 用 `rg16Float`，記憶體與頻寬為 `rgba16Float` 的 1/4、1/2，沿用 `input.pixelFormat` 即是；以 `savedTexture` 存下的不限，如單通道的統計。讀取格式沒有的通道得到 0，alpha 為 1。
- **略過**：`configure` 失敗時這一次的畫面不含此節點，原因列在統計，如 `context.scaledSize` 不需要放大時；尺寸、Property 或影片改變時 Flow 再呼叫 `configure`。
- **多次 dispatch**：一個節點只有一個 pass，其中可有多次 dispatch。中間紋理以 `configure` 回傳的 `scratch` 宣告（每張的尺寸與格式，含 `r16Float` 等單通道），每幀依序在 `pass.scratch`：Flow 隨畫面配置，與不同時使用的紋理共用記憶體，所以 `encode` 不必配置，節點也不必依尺寸保存狀態；內容在 pass 開始時未定義，讀前一次 dispatch 寫的紋理前自行加 barrier（Swift 為 `encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)`，Rust 為 `encoder.barrierAfterEncoderStages_beforeEncoderStages_visibilityOptions(MTLStages::Dispatch, MTLStages::Dispatch, MTL4VisibilityOptions::Device)`，需 `use` `objc2_metal` 的 `MTL4CommandEncoder`、`MTLStages` 與 `MTL4VisibilityOptions`）。每次 dispatch 可各用一個 `Metal4ComputeKernel`，`size` 為該次寫入的紋理（如 `pass.scratch[0]`）。
- **跨 hook 的紋理**：`savedTexture` 把輸出存成該名稱，hook 的畫面不變、尺寸不受限，之後（含其他 hook）的節點以 `bindings` 綁定（`pass.bindings` 依其順序，尺寸在 `context.bindings`），同 mpv 的 `//!SAVE` 與 `//!BIND`。綁定先找同一模組存下者，再找任何節點最後存下者（同 mpv 跨檔案的 `//!BIND`），名稱因此不必加前綴。
- **參數**：`properties` 列出的 Property 值在 `context.properties`（同 MCP 的 JSON：整數的 `double` 可能讀成 `.int`，用 `value.double` 取數值），改變時重新 `configure`。可列 Flow 已有的（見 [Property](properties.md)）或模組自己登記的 Property。
- **`configure` 到 `encode`**：`configure` 的決定（如讀到的 Property、選的模式）放進回傳的 `state`（Swift 為任何 `Sendable` 的 class，Rust 為 `Arc<dyn Any + Send + Sync>`），`encode` 從 `pass.state`（Rust 為 `pass.state::<T>()`）讀取該 plan 的，不存在節點上：`configure` 可能在舊的 plan 仍在 `encode` 時執行。值改變時 Flow 建新的 pipeline，GPU 用完舊的之後在主執行緒釋放其 `state`。需 capability `display.node.state`（SDK 預設列出）；Flow 沒有時 `pass.state` 為空。
- **資源**：自己的 buffer 與 texture 放進 residency set 回傳給 Flow；每幀的常數寫進 `pass.uniforms`（`pass.uniformLength` bytes，offset 須依 shader 的 struct 對齊），在 `pass.uniformAddress` 綁定。Swift 以 `pass.storeUniform(value, at: offset)`、Rust 以 `pass.store_uniform(offset, &value)` 寫入，超出範圍或未對齊即結束行程。
- **幀資訊**：`pass.storeFrameInfo(at: 0)`（Rust 為 `pass.store_frame_info(0)`）在 uniforms 的該 offset（16 的倍數）寫入 `FlowFrameInfo`（來源尺寸、幀數、亂數等，見 SDK 的 `Shaders/Include/Flow/ShaderABI.h`），shader 以 `#include "Flow/ShaderABI.h"` 讀取型別 `flow::FlowFrameInfo`。
- **釋放**：停用後到 Flow 放開節點之前仍可能被呼叫；Flow 在主執行緒、GPU 用完之後放開它。

### Swift

實作 `Metal4ShaderNode`，在 `HelloModule.activate` 加 `try components.register(InvertNode(host: host))` 註冊：

```swift
import FlowModuleSDK
import Metal

final class InvertNode: Metal4ShaderNode {
    let descriptor: NodeDescriptor
    let host: ModuleHost
    // 函式名稱與 argument table 的紋理、buffer 數。
    private let kernel = Metal4ComputeKernel(function: "invert", textures: 2)

    init(host: ModuleHost) {
        self.host = host
        descriptor = NodeDescriptor(id: host.componentID("invert"), hook: .main, isPointwise: true)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws {
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}
```

- `pass.scratch`、`pass.bindings` 只能以 `count` 與索引讀取，越界即結束行程；`[.device]` 等陣列字面值在 debug build 會配置記憶體，以 `encodeAllocations` 檢查（見[測試](#測試)）。
- 自己的 residency set 以 `residencySet` 回傳。

### Rust

實作 `ShaderNode` 與 `Metal4ShaderNode`，如放在 `src/invert.rs`，在 `lib.rs` 加 `mod invert;`，`HelloModule::activate` 加 `components.register_display_node(invert::InvertNode::new(self.host))?;` 註冊：

```rust
use flow_module_sdk::objc2::runtime::ProtocolObject;
use flow_module_sdk::objc2_metal::{MTL4ComputeCommandEncoder, MTLDevice};
use flow_module_sdk::*;

pub struct InvertNode {
    host: ModuleHost,
    // 函式名稱與 argument table 的紋理、buffer 數。
    kernel: Metal4ComputeKernel,
}

impl InvertNode {
    pub fn new(host: ModuleHost) -> Self {
        Self { host, kernel: Metal4ComputeKernel::new("invert", 2, 0) }
    }
}

impl ShaderNode for InvertNode {
    fn descriptor(&self) -> NodeDescriptor {
        NodeDescriptor { is_pointwise: true, ..NodeDescriptor::new(self.host.component_id("invert"), Hook::Main) }
    }

    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for InvertNode {
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        self.kernel.prepare(device, || self.host.make_shader_library(device, None))
    }

    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        self.kernel.dispatch(encoder, pass.output, |table| {
            table.set_texture(pass.input.texture, 0);
            table.set_texture(pass.output, 1);
        });
    }
}
```

- `dispatch` 依紋理的尺寸執行，`dispatch_threads`（Swift 為 `dispatch(_:width:height:)`）依指定的執行緒數，如只算紋理的一部分。`table` 以 `set_texture`、`set_address`（如 `pass.uniform_address`）綁定，索引須小於 `Metal4ComputeKernel::new` 給的數量，否則 panic。`pass.scratch` 為紋理的 slice，`pass.bindings` 以 `get`、`iter` 讀取；寫 uniforms 時 `encode` 取 `mut pass`。
- 自己的 residency set、buffer 與 texture 存在 `Metal4NodeObject`（如 `Metal4NodeObject<dyn MTLResidencySet>`），`prepare` 中以 `self.residency.prepare(device, || …)` 建立一次，`residency_set` 回傳 `self.residency.get()`；它是 `Send + Sync`，節點不必寫 `unsafe`。
- crate re-export 已開節點所需 feature 的 `objc2`、`objc2_metal`、`objc2_foundation`；用到其他 Metal API 時才自行依賴 `objc2-metal` 0.3.2 以上並開所需的 feature。

### C 與 C++

節點呼叫 Metal，以 Objective-C（C 專案，在 SwiftPM 的 C target 加 `.m` 檔）或 Objective-C++（C++ 專案）撰寫；`flow_module.h` 在 Objective-C 中把 Metal 物件宣告為 `id<MTLDevice>` 等。以 `register_display_node` 註冊，descriptor 為 JSON（鍵與預設值見 header 的 `FlowDisplayNode`）：

```objc
#include <flow_module.h>
#import <Metal/Metal.h>
#include <os/lock.h>
#include <string.h>

static const FlowHost *host;  // 入口保存
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static id<MTLComputePipelineState> pipeline;
static id<MTL4ArgumentTable> table;

static int32_t configure(void *ctx, const FlowNodeSpec *input, FlowStr context, FlowNodeTextures *textures,
                         FlowError *error) {
    (void)ctx, (void)context, (void)error;
    textures->output->width = input->width;
    textures->output->height = input->height;
    textures->output->pixel_format = input->pixel_format;
    return FLOW_OK;
}

static int32_t prepare(void *ctx, FlowMTLDevice device, FlowError *error) {
    (void)ctx;
    os_unfair_lock_lock(&lock);
    if (!pipeline) {
        FlowStr resources = {NULL, 0};
        if (host->resources_directory(host->ctx, &resources, error) == FLOW_OK) {
            NSString *path = [[NSString alloc] initWithBytes:resources.data length:resources.length
                                                    encoding:NSUTF8StringEncoding];
            NSURL *url = [NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"Hello.metallib"]];
            id<MTLFunction> function = [[device newLibraryWithURL:url error:nil] newFunctionWithName:@"invert"];
            MTL4ArgumentTableDescriptor *descriptor = [[MTL4ArgumentTableDescriptor alloc] init];
            descriptor.maxTextureBindCount = 2;
            table = [device newArgumentTableWithDescriptor:descriptor error:nil];
            pipeline = function ? [device newComputePipelineStateWithFunction:function error:nil] : nil;
        }
    }
    int32_t result = pipeline && table ? FLOW_OK : FLOW_ERROR_FAILED;
    if (result != FLOW_OK) host->error_set(host->ctx, error, FLOW_STR("cannot make invert"));
    os_unfair_lock_unlock(&lock);
    return result;
}

static void encode(void *ctx, FlowMTL4ComputeCommandEncoder encoder, const FlowMetal4NodePass *pass) {
    (void)ctx;
    [table setTexture:pass->input.gpuResourceID atIndex:0];
    [table setTexture:pass->output.gpuResourceID atIndex:1];
    [encoder setComputePipelineState:pipeline];
    [encoder setArgumentTable:table];
    [encoder dispatchThreads:MTLSizeMake(pass->output.width, pass->output.height, 1)
        threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
}

static const FlowMetal4Node metal4 = {.size = sizeof metal4, .prepare = prepare, .encode = encode};

// 在 activate 中呼叫；FlowModule.uses 另列 FLOW_CAP_DISPLAY_NODE 與 FLOW_CAP_DISPLAY_NODE_METAL4。
int32_t register_invert(const FlowComponentRegistry *registry, FlowError *error) {
    FlowComponentInfo info = {.size = sizeof info, .id = FLOW_STR("com.example.hello.invert")};
    FlowDisplayNode node = {.size = sizeof node, .runtime = FLOW_STR(FLOW_RUNTIME_METAL4),
                            .descriptor = FLOW_STR("{\"hook\": \"main\", \"isPointwise\": true}"),
                            .configure = configure, .runtime_interface = &metal4};
    return registry->register_display_node(registry->ctx, &info, &node, error);
}
```

C++ 專案把原始檔改為 `.mm`，`CMakeLists.txt` 改為（範本的註解列有這幾行）：

```cmake
project(Hello LANGUAGES CXX OBJCXX)
add_library(Hello SHARED Sources/Hello.mm)
target_compile_options(Hello PRIVATE -fobjc-arc)
target_link_libraries(Hello PRIVATE FlowModule::ABI "-framework Metal" "-framework Foundation")
set_target_properties(Hello PROPERTIES CXX_VISIBILITY_PRESET hidden OBJCXX_VISIBILITY_PRESET hidden)
```

### Sampler

Sampler 不自己 dispatch，而是提供一個函式，Flow 把它連入自己的 pass，每個輸出像素呼叫一次：在 `scale` 即縮放器（取代 Flow 的濾波），在其他 hook 以 1:1 取樣；其後的步驟併入同一個 pass，省下寫出、讀回一張紋理。沒有 scratch 紋理、`bindings` 與 `savedTexture`。函式的簽名同 SDK 的 `Shaders/Include/Flow/FlowShader.h` 的 `flow_sample`，名稱任意，以 `FLOW_SAMPLER` 在編譯期檢查（Flow 連結時不檢查，簽名不符的行為未定義）：

```cpp
#include "Flow/FlowShader.h"

[[visible]] float4 tint(texture2d<float> input, float2 position, float2 scale, constant void *uniforms) {
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    return input.sample(linear, position) * *static_cast<constant float4 *>(uniforms);
}
FLOW_SAMPLER(tint);
```

- **`prepare`**：回傳 library、函式名稱與選用的 function constants；Flow 以節點 id 與項目的參數快取 pipeline，故同一節點每次須回傳同一函式，且為同一組物件（SDK 保留每組新的到節點釋放）。library 須在給定的 device 上並有該 `[[visible]]` 函式，否則略過該節點。每組參數各編一組 pipeline 並留到結束，只影響 uniforms 的參數宜以 `update` 沿用節點。
- **`encode`**：在 Render 執行緒每幀寫入函式的 `uniforms`（`pass.uniformLength` bytes），不可阻塞或配置；`pass.state` 同節點的。
- **寫法**：Swift 實作 `Metal4SamplerNode`（`prepare(device:)` 回傳 `Metal4SamplerFunction(library:name:constants:)`，`encode(_ pass: Metal4SamplerPass)` 以 `storeUniform` 寫入），同樣以 `components.register(_:)` 註冊；Rust 實作 `ShaderNode` 與 `Metal4SamplerNode`，以 `components.register_sampler_node` 註冊，library 可存在 `Metal4NodeObject<dyn MTLLibrary>`；C 的 descriptor 加 `"isSampler": true`，`runtime_interface` 指向 `FlowMetal4Sampler`，`uses` 列 `FLOW_CAP_DISPLAY_SAMPLER_METAL4`（見 `flow_module.h`）。

```swift
final class TintNode: Metal4SamplerNode {
    let descriptor: NodeDescriptor
    let host: ModuleHost
    // 每次回傳同一個 library（import Synchronization）。
    private let cachedLibrary = Mutex<(any MTLLibrary)?>(nil)

    init(host: ModuleHost) {
        self.host = host
        descriptor = NodeDescriptor(id: host.componentID("tint"), hook: .scaled)
    }

    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    func prepare(device: any MTLDevice) throws -> Metal4SamplerFunction {
        let library = try cachedLibrary.withLock { cached in
            if let cached { return cached }
            let library = try host.makeShaderLibrary(device: device)
            cached = library
            return library
        }
        return Metal4SamplerFunction(library: library, name: "tint")
    }

    func encode(_ pass: Metal4SamplerPass) {
        pass.storeUniform(SIMD4<Float>(1, 0.9, 0.8, 1), at: 0)
    }
}
```

### 節點類型

固定節點（上述）以模組自己的 Property 控制；要讓使用者把節點加進清單、每一項帶自己的參數（同一類型可加多次），改註冊節點類型（capability `node.type`）：

- **類型**：`id`（同元件 id）、`title`（英文）、`graph` 與 `parameters`（數值、布林或選項，各有名稱、標題與預設值；數值需有範圍，超出時取最近的值，`type` 與 `bypass` 為保留名稱）。類型出現在 `render.node-types`；`graph` 為 Display（預設）時 `render.display-nodes`、為 Frame 時 `render.frame-nodes` 的項目以 `type` 指名它。
- **`make`**：在主執行緒以外呼叫，可阻塞（如編譯），可能同時多個；收到該項目正規化後的參數，依序回傳節點（id 可在項目間重複）：Display 為在 hook 內執行的節點或 sampler，Frame 為 Frame Graph 節點。失敗即略過該項目，原因列在統計。Flow 不再使用該項目的節點時（如移除項目）在主執行緒釋放它們；Frame 的項目在每次建置 Frame Graph 時（如開啟檔案）重新 `make`。
- **`update`**：只用於 Display。參數改變時在主執行緒呼叫，不可阻塞，回答 `make` 交出的節點能否沿用；沿用的節點在 `configure` 的 `context.arguments` 收到新參數，否則 Flow 重新 `make`。預設不沿用。
- **Frame Graph 節點**：`Metal4FilterNode`，每個輸入幀一個同時間的輸出幀，與 Flow 內建的節點同在一段：Flow 直接讀幀的平面（zero-copy）、提供輸出，並負責 commit 與等 GPU。`pixelFormats` 為可讀的排列（第一個節點的即 decoder 可輸出者）；`prepare(input:device:)` 在背景、每段一次，建 pipeline 並回傳輸出的 `StreamSpec`（尺寸、排列、色彩可變，幀率不可）；`encode` 每幀一次、不可阻塞，讀 `pass.input` 的平面、寫滿 `pass.output` 的每個平面（平面 `i` 為 `r8Unorm`、`rg8Unorm`、`r16Unorm` 或 `rg16Unorm`，樣本同排列的儲存方式）。C 的 `prepare` 收到的輸出已填成輸入，只改不同處。
- **寫法**：Swift 實作 `NodeType`（Frame 另設 `graph` 為 `.frame`），`make` 回傳 `[any RenderNode]`（Display 為 `Metal4ShaderNode` 或 `Metal4SamplerNode`，Frame 為 `Metal4FilterNode`），以 `components.register(_:)` 註冊；Rust 實作 `NodeType`（Frame 的 `graph` 回傳 `NodeGraph::Frame`），`make` 回傳 `EntryNode`（`EntryNode::shader`、`sampler` 或 `filter`），以 `components.register_node_type` 註冊；C 為 `FlowNodeType` 與 `register_node_type`，`make` 經 `FlowNodeSink.add_display_node` 或 `add_frame_node` 交出節點（見 `flow_module.h`）。圖不符的節點被拒。測試時 `TestHost` 的 `nodeType(_:)`／`node_type` 同 Flow 檢查參數，`make`（Frame 為 `makeFilterNodes`／`make_filter_nodes`）在另一個執行緒執行；Swift 的 `TestFilterNode.run` 以 IOSurface-backed 的 `CVPixelBuffer` 在 GPU 上跑一幀。

```swift
struct Passes: NodeType {
    let host: ModuleHost
    var id: String { host.componentID("passes") }
    var title: String { "Passes" }
    var parameters: [NodeParameter] {
        [NodeParameter(name: "count", title: "Count", kind: .number(1...3, isInteger: true), defaultValue: .int(1))]
    }

    func make(_ arguments: [String: PropertyValue]) throws -> [any RenderNode] {
        (0..<Int(arguments["count"]?.double ?? 1)).map { _ in InvertNode(host: host) }
    }
}
```

## 測試

兩種測試互補：**單元測試**以各語言的假 Flow 直接呼叫模組，快、可逐一檢查元件；**`flow-module test`** 以 Flow 本身的載入器載入打包好的 `.flowmodule`，檢查任何模組都應通過的項目。

### Swift 與 C

`FlowModuleSDKTesting` 的 `TestHost` 是假的 Flow：它像 Flow 一樣載入、啟用模組並經 C ABI 呼叫元件，所以不用開 Flow 就能測：

```swift
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
@testable import Hello
import Testing

@MainActor
struct HelloTests {
    @Test func readsHelloURLs() throws {
        let host = try TestHost(HelloModule.self)
        try host.activate()
        let source = try host.open(#require(URL(string: "hello://world")))
        #expect(try source.read(count: 8, at: 0) == Array("hello".utf8))
    }

    // activate 也註冊了上面的 InvertNode(host: host)。
    @Test(.enabled(if: TestDisplayNode.supportsMetal4)) func inverts() throws {
        let host = try TestHost(HelloModule.self, resources: Bundle.module.resourceURL)
        try host.activate()
        let invert = try #require(host.displayNode("invert"))
        let output = try invert.render(TestImage(width: 2, height: 1, fill: SIMD4(1, 0.5, 0, 1)))
        #expect(output.pixels == [SIMD4(0, 0.5, 1, 1), SIMD4(0, 0.5, 1, 1)])
        #expect(try invert.encodeAllocations(TestImage(width: 2, height: 1)) == 0)
    }
}
```

- `TestHost(HelloModule.self)` 直接呼叫模組的入口；模組 id 取自測試檔以上第一個 `flowmodule.json` 的 `id`，所以 manifest 與程式的 id 不一致時 `activate` 失敗。不在 package 裡時以 `moduleID:` 指定。C 範本的測試用 `TestHost()`，呼叫測試連結的 C target 的 `flow_module_v0`；其餘用法相同，但 C target 沒有 `Bundle.module`，metallib 在測試 bundle 旁的 `<package>_<target>.bundle`：

    ```swift
    private final class TestBundle {}

    let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
    let host = try TestHost(resources: Bundle(url: products.appending(path: "Hello_Hello.bundle"))?.resourceURL)
    ```

- `capabilities` 可模擬較舊、缺少某些 capability 的 Flow；`storage` 為 `storageDirectory()` 的資料夾；`resources` 為 `resourcesDirectory()` 回傳的資料夾：`FlowMetalLibrary` 編的 metallib 在模組 target 的 `Bundle.module.resourceURL`（測試以 `@testable import` 取得；模組本身不要用 `Bundle.module`）。
- `mediaSource("source")`、`demuxer(_:)`、`videoDecoder(_:)`、`audioDecoder(_:)`、`subtitleDecoder(_:)`、`displayNode(_:)`、`nodeType(_:)` 以不含模組 id 的名稱取得註冊的元件，`mediaSources` 等為全部；`open(_:)` 同 Flow 依 scheme 選 media source。decoder 會記錄輸出的幀、PCM 與字幕事件；`logs` 是模組寫的 log。
- `render` 在 GPU 上跑一次節點並讀回輸出（需 Metal 4，以 `.enabled(if: TestDisplayNode.supportsMetal4)` 略過）：`hook` 取自 descriptor，`TestImage` 為該 hook 的輸入（luma 平面為 `r16Float`、chroma 為 `rg16Float`，只取前 1、2 個通道，其餘為 `rgba16Float`；以 `storage` 改變，見下），`nativeSize`、`scaledSize` 預設為輸入的尺寸，`properties` 與 `bindings`（依名稱）為 `configure` 收到的值；`encode` 沒有寫滿輸出即失敗。sampler 的函式連入每個像素呼叫一次 `flow_sample` 的 kernel 執行，同 Flow 的 1:1 取樣。
- `TestImage.storage` 決定輸入與 `bindings` 的紋理如何存放像素，`render`、`encodeAllocations` 與 `gpuTimes` 皆適用：`.decoded(bitDepth: 10)` 為解碼的平面，10-bit 整數存在 `r16Unorm` 的低位元，由 `pass.input.multiplier` 換算成正規化的值，用來檢查節點乘上它；`.float(.r16Float)` 等為該格式。`render` 的結果帶著節點輸出的格式，直接作為下一個節點的輸入或 `bindings` 即同 Flow：

    ```swift
    let luma = TestImage(width: 2, height: 1, fill: SIMD4(repeating: 0.5), storage: .decoded(bitDepth: 10))
    let statistics = try node.render(luma)                                    // savedTexture，r16Float
    let output = try reader.render(luma, bindings: ["STATISTICS": statistics]) // 綁定 r16Float
    ```

- `encodeAllocations` 回傳一次 `encode` 在該執行緒配置記憶體的次數，應為 0；GPU 不執行。Metal 本身的配置也計入，其 debug layer（`MTL_DEBUG_LAYER`）每次呼叫都配置，量測時關閉。
- `gpuTimes(_:frames:)` 以 `render` 的參數把同一幀跑 `frames` 次，回傳每幀的 GPU 時間，供模組的 benchmark 使用；`TestFilterNode.gpuTimes` 同。每次等前一幀完成，紋理與 uniforms 只建一次，輸出不讀回；比較最小值或中位數（前幾幀較慢），量測時關閉 Metal 的 validation。多個節點依序以 `render` 的輸出作為下一個的輸入，各自量測後相加：

    ```swift
    let times = try node.gpuTimes(TestImage(width: 1920, height: 1080), scaledSize: PixelSize(width: 3840, height: 2160), frames: 60)
    print(times.min() ?? .zero)
    ```

- 要指定紋理時，`configure` 後以 `run(input:textures:)` 跑一次 pass 並取得輸出的紋理：`output` 取代新建的輸出（如 drawable，需 `shaderWrite`），`uniforms` 取代 Flow 給的 256 bytes（shared 的 `MTLBuffer`）以檢查 `encode` 寫入的值，兩者須在系統預設的 `MTLDevice` 上；`bindings`、`headroom`、`frameInfo` 為 `pass` 的對應值。`encodeAllocations(input:textures:)` 接受同樣的參數。
- 檢查有沒有洩漏：`retire()` 並放開所有物件後，`isDestroyed` 應為 `true`，`liveReferences` 應為 0。

### Rust

`TestHost` 在 crate 的 feature `testing`，名稱同 Swift（`media_source("source")`、`open`、`logs`、`live_references`、`is_destroyed` 等）。範本已在 `[dev-dependencies]` 開啟它，測試放在 `tests/`（`crate-type` 含 `rlib`）：

```rust
use flow_module_sdk::ModuleError;
use flow_module_sdk::testing::TestHost;
use hello::HelloModule;

#[test]
fn reads_hello_urls() -> Result<(), ModuleError> {
    let host = TestHost::new::<HelloModule>()?;
    host.activate()?;
    let source = host.open("hello://world")?;
    let mut bytes = [0; 8];
    assert_eq!(source.read(&mut bytes, 0)?, 5);
    Ok(())
}
```

- `TestHost::new::<HelloModule>()` 的模組 id 取自 package（`CARGO_MANIFEST_DIR`）的 `flowmodule.json`；`TestHost::builder()` 另可設 `module_id`、`capabilities`、`storage`、`resources`，再 `load::<HelloModule>()`。
- `host.packet(track, bytes)` 建立給 decoder 的 packet；decoder 記錄幀、PCM 與字幕事件。
- 節點只有 `configure`、`prepare`、`set_quality`（sampler 另有寫入 uniforms 的 `encode_uniforms`），`encode` 由 `flow-module test` 檢查。`cargo test` 不編 shader，`prepare` 要的 metallib 由 `flow-module build` 編到 `.build/flow-module/`，先 build 再以 `resources` 指向它：

    ```rust
    use flow_module_sdk::objc2_metal::MTLCreateSystemDefaultDevice;
    use flow_module_sdk::testing::TestHost;
    use flow_module_sdk::*;
    use hello::HelloModule;

    #[test]
    fn prepares_invert() -> Result<(), ModuleError> {
        let resources = concat!(env!("CARGO_MANIFEST_DIR"), "/.build/flow-module");
        let host = TestHost::builder().resources(resources).load::<HelloModule>()?;
        host.activate()?;
        let invert = host.display_node("invert").expect("activate registers it");
        let size = PixelSize { width: 64, height: 64 };
        let input = NodeSpec { size, pixel_format: TextureFormat::Rgba16Float, offset: [0.0, 0.0] };
        assert_eq!(invert.configure(&input, &NodeContext::new(Hook::Main, size, size))?, input.into());
        invert.prepare(&MTLCreateSystemDefaultDevice().expect("a Metal device"))
    }
    ```

- `NodeContext::new(hook, native_size, scaled_size)` 之外的欄位（`properties`、`bindings` 等）直接設定。

### C++

範本的 `Tests/<名稱>Tests.cpp` 是最小的假 Flow：完整的 `FlowHost`（log、錯誤、`FlowRef`、`module_id`）與記錄註冊 id 的 registry（同 Flow 拒絕不以模組 id 開頭的 id），在 `main` 中啟用模組並檢查 log 與註冊的 id；以 `ctest --test-dir .build/cmake` 執行（逾時 30 秒）。

### `flow-module test`

```sh
flow-module build
flow-module test     # 或 flow-module test <檔案>
```

以 Flow 的載入器檢查 `.build/flow-module/<id>-<version>.flowmodule`（或給定的檔案），每項檢查在各自的行程中執行，模組 crash 或卡住只使該項失敗：

| 項目 | 檢查 |
| --- | --- |
| `activate` | 載入並啟用，Flow 不因 capability（須列在 `uses`）、id（須以模組 id 加 `.` 開頭）或重複而拒絕註冊；停用後再啟用註冊相同的元件 |
| `destroy` | 解除安裝後 Flow 放開一切，模組的 `destroy` 執行（模組未殘留自己的 `FlowRef`） |
| `nodes` | 各 Metal 4 節點與 sampler，含 Display Graph 節點類型以每種選項（choice 與布林參數的組合，超過 64 種時每個值各一次）`make` 的，以 64×64 放大到 128×128 的輸入與該項的參數 `configure`（`bindings` 皆與輸入同規格），再 `prepare` 不失敗。`configure` 失敗即[略過](#規則)，仍會 `prepare` 以檢查 shader；輸出不合[規則](#規則)而 Flow 會略過者（缺少畫面的通道，或 `scale` 起的尺寸、offset）則失敗；預設值以外的選項可在 `make` 失敗 |
| `encode` | 各沒有 `bindings` 且 `configure` 未略過的 Metal 4 節點（節點類型只取預設參數）經 Flow 的 adapter 跑一幀（sampler 的函式連入每個像素呼叫一次 `flow_sample` 的 kernel）：開啟 Metal 的 API 與 shader validation 時沒有錯誤、寫滿輸出，關閉時同一個 encoder 中第二次 `encode` 不配置記憶體 |
| `frame-encode` | 各 Frame Graph 節點類型以預設參數 `make` 的節點在 Flow 的段跑一幀，開啟 Metal 的 API 與 shader validation 時沒有錯誤 |
| `requires` | manifest 的 `requires` 有 Flow 缺少的 capability 時不載入 |

- `activate` 失敗時，之後需要啟用的項目標為 `skip: activate failed`；模組不使用某 capability 時略過相關項目，沒有 Metal 4 GPU 時略過節點的項目。
- `flow-module-conformance` 隨 `flow-module` 安裝；不在 `flow-module` 旁也不在 `PATH` 時以 `--runner` 指定。
- 各語言 SDK 的作者另以 `--spec` 跑 `SDK/conformance/SPEC.md` 的情境（模組須實作其標準範例與觀測函式）；`--scenarios <資料夾>` 改用其他情境，`--scenario <名稱>`（可重複）只跑指定者。

## 建置與打包

| 指令 | 作用 |
| --- | --- |
| `flow-module build` | 依 `Package.swift`、`Cargo.toml` 或 `CMakeLists.txt` 建置 arm64 release 並打包為 `.build/flow-module/<id>-<version>.flowmodule`，刪除其他版本的 |
| `flow-module verify [<檔案>]` | 以 Flow 安裝時的規則檢查 `.flowmodule` 或解開的 bundle |
| `flow-module test [<檔案>]` | 以 Flow 的載入器檢查模組（見[測試](#flow-module-test)） |
| `flow-module run [<檔案>]` | 建置後以 `--module` 開一個新的 Flow（見[啟動參數](cli.md#flowapp-的啟動參數)），Flow 結束後返回 |
| `flow-module install [<檔案>]` | 在 Flow 開啟 `.flowmodule`，確認後安裝（同在 Finder 開啟） |
| `flow-module pack --binary <dylib> --manifest <flowmodule.json>` | 以其他方式建置時打包 |
| `flow-module checksum <檔案>` | 印出 SHA-256 |
| `flow-module catalog lint [<清單>]` | 檢查 [Community Modules](#community-modules) 的清單，並下載其中每個模組，比對 SHA-256 與 manifest、同 `verify` 檢查；`--offline` 只檢查清單 |
| `flow-module help <指令>` | 印出指令的選項 |
| `flow-module --version` | 印出 ABI、`init` 所用的 SDK 版本與支援的 capability |

- `verify`、`test`、`install` 不給檔案時，取目前資料夾（或 `--package-path`）的專案以 `build` 打包的檔案；`run` 不給檔案時先 `build`。
- 有多個 dynamic library 時，`build` 以 `--product` 指定（SwiftPM 的 product、Rust 的 library、CMake 的 target）。Cargo 的 `version` 須與 manifest 的相同。CMake 建置在 `.build/cmake/`。
- `--output` 指定輸出路徑；`--resources <資料夾>` 放進 `Contents/Resources/`；`--framework <dylib>`（可重複）放進 `Contents/Frameworks/`，以 `@loader_path/../Frameworks/` 連結。
- `run` 與 `install` 以 `--app` 指定 Flow.app。
- `build` 把專案根目錄的 `LICENSE`、`LICENSE.txt` 或 `LICENSE.md` 放進 `Contents/Resources/`：MIT 等授權要求每份副本附上聲明，模組帶有第三方的程式碼或權重時，把它們的聲明也寫進去。`pack` 以 `--resources` 放入。
- `build` 以 `strip -x` 去掉打包的 dylib 的 local symbol（建置系統的輸出不變），Swift 的約小一半，並把符號留在旁邊的 `<id>-<version>.dSYM`。使用者的 crash report 只有模組內的位移（`libHello.dylib` 那行 `+` 之後的數字），以 `atos -arch arm64 -o <id>-<version>.dSYM -offset $(printf 0x%x <位移>)`（位移須為十六進位）查出函式，建置時有除錯資訊者（SwiftPM 預設有）另有檔名與行號。重新建置同一版本會取代它，所以發布時與 `.flowmodule` 一起保存，但不必附到 release。`pack` 不 strip，可用於 debug 建置的 dylib。
- 打包時自動以 `codesign -s -` 重簽並執行 `verify`。

`verify` 檢查以下各項；Flow 以 `--module` 載入時只檢查 `abi` 與 `requires`，自行打包的 bundle 發布前請先跑 `verify`。

- manifest 有效，id 合規則。
- binary 為 arm64、最低 macOS 版本不高於本機，且匯出 `flow_module_v<abi>`；`abi` 與 `requires` 為 Flow 支援的（`build` 在建置前即檢查）。
- 系統以外的依賴都在 `Contents/Frameworks/`，以 `@loader_path` 連結且 install name 不重複；symlink 不指到 bundle 外。
- 每個 dylib 都有完整的簽章（ad hoc 即可）。
- `Contents/Resources/` 的 `.metallib` 為一般檔案且是 Metal library。
- zip 內沒有絕對路徑、`..`、重複名稱或 symlink 之下的項目。
- `Contents/Resources/` 沒有 `LICENSE`、`LICENSE.txt` 或 `LICENSE.md` 時只警告，仍通過；列入 [Community Modules](#community-modules) 則必須有。

## Manifest

`flowmodule.json`：

```json
{
  "id": "com.example.hello",
  "name": "Hello",
  "version": "0.1.0",
  "abi": 0,
  "requires": ["media.source"],
  "placement": "last",
  "license": "MIT",
  "repository": "https://github.com/example/hello"
}
```

| 鍵 | 說明 |
| --- | --- |
| `id` | 必要；反向 DNS，也是模組資料夾的名稱與元件 id 的前綴 |
| `name` | 必要；顯示名稱 |
| `version` | 必要；SemVer |
| `abi` | 必要；ABI 版本，須與入口 `flow_module_v<abi>` 相符 |
| `requires` | Flow 不支援其中任一 capability 就不載入模組；不列時，缺少的元件在 `activate` 註冊失敗 |
| `provides` | 提供的 `codecs`（FFmpeg 的 codec 名稱）、`schemes`、`runtimes` |
| `placement` | 偏好順序：`"first"`、`"last"`（預設）、`{"before": "<id>"}`、`{"after": "<id>"}` |
| `license` | SPDX 授權 |
| `repository` | https 網址 |

manifest 的 capability 以字串表示，如 `media.source`、`video.decoder`，對應 Swift 的 `Capability`、Rust 的 `Capability`、C 的 `FLOW_CAP_*`。不認得的鍵會被忽略。

## `.flowmodule`

一個 zip，根目錄為 `Contents/`：

```
Contents/
├── flowmodule.json
├── MacOS/<binary>.dylib   # 模組本體，此目錄只能有一個 dylib
├── Frameworks/            # 自帶的 dylib（選用）
└── Resources/             # 資源（選用），如 metallib 與 LICENSE
```

## 發布

把 `flow-module build` 輸出的 `<id>-<version>.flowmodule` 附到 GitHub release，使用者即可以 GitHub 網址安裝與檢查更新。

- 版本取自附件檔名，tag 不限格式（如 `v1.2.0`、`av1-v1.2.0`）；只看最近 100 個 release，略過 draft 與 prerelease。
- 一個 repository 可發布多個模組：各模組以自己的 release 或在同一個 release 附上各自的附件。
- 使用者可輸入的網址：
    - `https://github.com/<owner>/<repo>`：repository 只有一個模組時，安裝其最新版本。
    - `…/releases/tag/<tag>`：該 release 只有一個模組時安裝它。
    - `…/tree/<ref>/<path>`：模組的資料夾，以其中 `flowmodule.json` 的 id 安裝最新版本；適用於多個模組的 repository。`<ref>` 不可含 `/`，分支名含 `/` 時改用 tag 或 commit SHA。
    - `…/releases/download/<tag>/<file>.flowmodule`：該附件。
- 檔名不是 `<id>-<version>.flowmodule` 的附件只能以 release 或附件網址安裝，且須為該 release 唯一的 `.flowmodule`；「檢查更新」不會找到它。

## Community Modules

列入 [Community Modules](https://flow.lanstar.dev/modules) 的模組，使用者可在「設定 › 模組」直接安裝。

1. 依[發布](#發布)把 `.flowmodule` 附到 release；附件網址須為 https，之後不再變動。
2. 以 PR 在 `community/modules.json` 的 `modules` 加入一筆：

    ```json
    {
      "id": "com.example.hello",
      "name": "Hello",
      "description": "Says hello in the console.",
      "version": "0.1.0",
      "abi": 0,
      "url": "https://github.com/example/hello/releases/download/v0.1.0/com.example.hello-0.1.0.flowmodule",
      "sha256": "<flow-module checksum 的輸出>",
      "repository": "https://github.com/example/hello",
      "license": "MIT"
    }
    ```

    `description` 為一句英文；`id`、`name`、`version`、`abi`、`license`、`repository` 與模組的 `flowmodule.json` 相同（其中須有 `license` 與 `repository`），且模組須帶 `LICENSE`（見[建置與打包](#建置與打包)）。
3. 在 repo 根目錄以 `flow-module catalog lint` 檢查，PR 的 CI 也會執行。

- 發布新版本時以 PR 更新 `version`、`url` 與 `sha256`。從清單安裝的模組只依清單更新。
- 列入只表示經過審查，不是簽章；模組仍以 Flow 的權限執行。

## 版本

- **ABI**：`flow_module_v<major>` 的 major，只在破壞性變更時遞增，與 Flow 的版本無關。
- **Capability**：新功能以新的 capability 加入，舊模組不受影響；`x-` 開頭的不保證穩定。
- **SDK**：`flow-module-sdk` 的 major 等於 ABI major，minor 隨新增的 capability 或 product（如 plugin）；以 `from:` 引用即可取得同一 ABI 的更新。Rust SDK（crates.io 的 crate `flow-module-sdk`、`flow-module-sdk-sys`）的版本規則相同，但 Cargo 把 0.x 的 minor 視為不相容，ABI 0 期間須手動改版本取得新 capability。
- **Shader 標頭**：SDK 的 `Shaders/Include/Flow/` 與 Flow 的相同，`FLOW_SHADER_ABI_MAJOR` 只表示原始碼的相容；`FlowFrameInfo` 只追加欄位，舊的 Flow 未提供的欄位讀為 0。Cargo 與 CMake 專案以 `flow-module` 內附的標頭編譯 shader。
- **`flow-module`**：與 Flow 同版本發行；`--version` 列出它支援的 capability。`verify` 或 `build` 回報 manifest 的 `requires` 有它不支援的 capability 時，可能是拼錯（拼字相近者附上它支援的名稱），或工具比模組的 SDK 舊：比對訊息列出的 capability 後更新 `flow-module`。

## 常見問題

- **`'Flow/ShaderABI.h' file not found`**：target 少了 `exclude: ["Shaders"]`，SwiftPM 自行編譯了 `.metal`。
- **`Display Graph shaders need Xcode's Metal Toolchain`**：安裝 Xcode 後執行 `xcodebuild -downloadComponent MetalToolchain`。
- **Console 出現「Class … is implemented in both」**：類別名稱有 `FlowModuleSDK` 時，是模組的 `Package.swift` 少了 SDK 的 `moduleAliases`（見 [Swift](#swift)，`flow-module build` 也會警告並印出要補的值）；其他的是兩個模組的 target 同名，改名其一。
- **`… is not in the module's uses`**：註冊的元件的 capability 不在模組的 `uses`（C 為 `FlowModule.uses`），加上它。
- **`… .size is 0; set it to sizeof(…)`**：C／C++ 的 vtable 或 struct 沒設 `size`。
- **以本機的 SDK 開發**：`flow-module init --sdk <checkout>` 建立的專案使用 Flow 的 checkout 中的 SDK。已建立的專案自行修改：Swift 與 C 把依賴改為 `.package(path: "<checkout>/Packages/ModuleSDK")`，`package: "flow-module-sdk"` 改為 `package: "ModuleSDK"`（本機依賴以資料夾名稱為 package 名稱）；Rust 在 `Cargo.toml` 加 `[patch.crates-io]` 的 `flow-module-sdk = { path = "<checkout>/SDK/rust/flow-module-sdk" }`；CMake 在 `FetchContent_MakeAvailable` 前加 `set(FETCHCONTENT_SOURCE_DIR_FLOW_MODULE_SDK "<checkout>/Packages/ModuleSDK")`。
