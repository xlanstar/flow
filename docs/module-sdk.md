# 模組開發

> 用 Swift、C、C++ 或 Rust 為 Flow 寫第三方模組，加入新的來源、容器格式、解碼器或影像處理。

模組是一個 dylib，Flow 啟動時載入它，它再向 Flow 註冊元件，例如讀取 `smb://` 的 media source、某種編碼的解碼器，或放大畫面的 Display Graph 節點。你用 Swift SDK（`FlowModuleSDK`）、[Rust SDK](#rust)（crate `flow-module-sdk`）或 C ABI（`flow_module.h`）實作，用 `flow-module` 建立專案、測試與打包成 `.flowmodule`。以下以 Swift 為例。

**注意**：ABI 0 為預覽，任何版本都可能變更（見[版本](#版本)）。

## 快速開始

需要 Apple Silicon、macOS 26 以上與 Swift 6.2 以上（Xcode 或 Command Line Tools）；[Display Graph 節點](#display-graph-節點)的 shader 另需 Xcode 與 Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`）。

```sh
brew install xlanstar/tap/flow-module   # 見 installation.md#flow-module
flow-module init --id com.example.hello hello
cd hello
swift test           # 以假的 Flow 測試
flow-module run      # 建置、打包，開一個新的 Flow 載入它
```

`init` 建立一個 Swift package：

| 檔案 | 內容 |
| --- | --- |
| `flowmodule.json` | [manifest](#manifest) |
| `Package.swift` | dynamic library，依賴 [`flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) |
| `Sources/Hello/Hello.swift` | 模組 |
| `Sources/Hello/Shaders/` | [shader](#display-graph-節點)，空的 |
| `Tests/HelloTests/HelloTests.swift` | 測試 |

- `--id` 為反向 DNS，不可用 `dev.lanstar.flow.` 開頭；`--name` 為顯示名稱，預設為資料夾名稱。
- `--lang rust` 改產生依賴 Rust SDK 的 Cargo 專案（Rust 1.85 以上，見 [Rust](#rust)），以 `cargo test` 跑 `tests/` 的測試。
- `--lang c`、`cpp` 改產生直接用 `flow_module.h` 的專案（C++ 需 CMake 3.24 以上），規則寫在 header 的註解：C 為 SwiftPM package，C++ 為 CMake 專案（以 FetchContent 取得 SDK 的 header），在 `flow-module build` 之後以 `ctest --test-dir .build/cmake` 跑範本的測試。
- 不覆寫已有的檔案。

## 寫一個模組

以下模組讓 Flow 能開啟 `hello://` 網址，內容為 `hello` 五個 byte：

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
        guard offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }
}
```

### 生命週期

1. Flow 呼叫入口一次，在主執行緒以 `init(host:)` 建立模組。要拒絕載入（如缺少需要的 capability，可查 `host.capabilities`）就拋 `ModuleError(.incompatible, …)`。
2. 每次啟用時呼叫 `activate`，在這裡註冊元件；停用時呼叫 `deactivate`，Flow 自動撤銷註冊。
3. Flow 放開所有元件後才釋放模組；dylib 不會卸載。

### 可以註冊的元件

`FlowModule.uses` 預設為 SDK 支援的全部 capability（`Capability.all`），要排除某些或加上 `x-` capability 時才覆寫；註冊 Flow 或 `uses` 缺少的 capability 會失敗，訊息說明是哪一邊缺。Flow 有多個實作可選時依偏好順序逐一嘗試，外部模組預設排在內建模組之後；要搶在內建的前面，在 manifest 設 [`placement`](#manifest)。

| capability | 註冊 | 誰呼叫、在哪 |
| --- | --- | --- |
| `.mediaSource` | `MediaSourceFactory` → `MediaSource` | 依 URL scheme 選用；`open`、`read` 可阻塞於 I/O |
| `.mediaDemuxer` | `DemuxerFactory` → `Demuxer` | `probe` 分數最高者；之後的呼叫都在同一條背景執行緒 |
| `.videoDecoder` | `VideoDecoderFactory` → `VideoDecoder` | 依 `support` 選用；幀須為 IOSurface-backed 的 `CVPixelBuffer`，交給 `FrameSink` |
| `.audioDecoder` | `AudioDecoderFactory` → `AudioDecoder` | 依 `support` 選用；PCM 寫入 `PCMSink` |
| `.subtitleDecoder` | `SubtitleDecoderFactory` → `SubtitleDecoder` | 依 `support` 選用；事件寫入 `SubtitleEventSink` |
| `.displayNode`、`.displayNodeMetal4` | `Metal4ShaderNode` | 見 [Display Graph 節點](#display-graph-節點) |

- 元件與節點的 id 須以模組 id 加 `.` 開頭（如 `com.example.hello.source`），否則註冊失敗；模組 id 為 `host.moduleID`（C 為 `FlowHost.module_id`），即 manifest 的 `id`，以 `host.componentID("source")` 組成。
- `make`、`open` 拋錯時 Flow 改試下一個實作。
- 元件的方法都在 Flow 的背景執行緒呼叫，可阻塞；只有 `cancel` 可能來自任何執行緒，用來讓阻塞中的呼叫盡快返回。
- 各方法的細節寫在 SDK 的文件註解。

**Packet 的記憶體**：decoder 收到的 `packet.bytes` 只在 `decode` 期間有效，之後還要用就對 `packet.owner` 呼叫 `retain()`，用完 `release()`。demuxer 交出的 packet 指向自己的 buffer 時，以 `host.makeReference(to:)` 包住持有 buffer 的物件作為 `owner`，Flow 用完會釋放。

### 錯誤、log 與資料

- 拋 `ModuleError` 可指定代碼（如 `.resetRequired`）；其他 error 一律當成 `.failed`，訊息為其描述。`ModuleError` 與 Flow 的 log 都以 `訊息 (代碼)` 顯示，代碼為小寫的 `FLOW_ERROR_*` 名稱，如 `Flow lacks media.demuxer (incompatible)`。
- `host.log(.info, "…")` 寫入 Flow 的 log，以 `log stream --predicate 'subsystem == "Flow" && category == "com.example.hello"'` 查看。
- `host.storageDirectory()` 是模組專屬的資料夾，`host.resourcesDirectory()` 是 `.flowmodule` 的 `Contents/Resources/`（如 metallib；不要用 `Bundle.module`，Flow 中解析不到）。

### Display Graph 節點

節點在 Flow 的 Metal 4 runtime 上處理每一幀畫面，如放大、銳化。實作 `Metal4ShaderNode` 並以 `components.register(_:)` 註冊；shader 放在 target 的 `Shaders/`（如 `Sources/Hello/Shaders/Invert.metal`），由 SDK 的 plugin `FlowMetalLibrary` 編成 `<target>.metallib`。範本的 target 已接上：

```swift
.target(
    name: "Hello",
    dependencies: [.product(name: "FlowModuleSDK", package: "flow-module-sdk")],
    exclude: ["Shaders"],  // 否則 SwiftPM 也會自行編譯 .metal
    plugins: [.plugin(name: "FlowMetalLibrary", package: "flow-module-sdk")]
),
```

- include path 含 SDK 附的標頭，`#include "Flow/ShaderABI.h"` 等即可使用 Flow 的 Shader ABI；自己的標頭放在 target 的 `Shaders/Include/`。
- `flow-module build` 把它放進 `.flowmodule` 的 `Contents/Resources/`，模組以 `host.makeShaderLibrary(device:)` 載入（只有一個 `.metallib` 時不必給名稱，否則以 `named: "Hello"` 指定）；測試見[測試](#測試)。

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

    // 主執行緒：回傳輸出的規格；拋錯即略過這個節點。
    func configure(input: NodeSpec, context: NodeContext) throws -> NodeTextures {
        NodeTextures(output: input)
    }

    // 任一執行緒，可能同時：建立 pipeline state；同一個 device 只建一次。
    func prepare(device: any MTLDevice) throws {
        try kernel.prepare(device: device, library: host.makeShaderLibrary(device: device))
    }

    // Render 執行緒，每幀：不可阻塞或配置記憶體。
    func encode(_ encoder: any MTL4ComputeCommandEncoder, pass: Metal4NodePass) {
        kernel.dispatch(encoder, size: pass.output) { table in
            table.setTexture(pass.input.texture.gpuResourceID, index: 0)
            table.setTexture(pass.output.gpuResourceID, index: 1)
        }
    }
}
```

- **位置**：`hook` 為 mpv 的 hook（見 [Hook Points](architecture/rendering.md#hook-points)），其畫面即 `pass.input`；同一 hook 的節點依註冊順序執行。順序依模式而變時，依位置註冊節點，由 `configure` 決定該位置做什麼，不需要時拋錯略過。
- **輸出**：`configure` 回傳的 `output` 的尺寸與格式即 `pass.output`，如放大 2 倍就回傳兩倍的尺寸；`scale` 之後只能是 `context.scaledSize`。
- **略過**：`configure` 拋錯時這一次的畫面不含此節點，原因列在統計，如 `context.scaledSize` 不需要放大時；尺寸、Property 或影片改變時 Flow 再呼叫 `configure`。
- **多次 dispatch**：一個節點只有一個 pass，其中可有多次 dispatch。中間紋理以 `configure` 回傳的 `scratch` 宣告（每張的尺寸與格式，含 `r16Float` 等單通道），每幀依序在 `pass.scratch`：Flow 隨畫面配置，與不同時使用的紋理共用記憶體，所以 `encode` 不必配置，節點也不必依尺寸保存狀態；內容在 pass 開始時未定義，讀前一次 dispatch 寫的紋理前自行加 barrier（`encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)`）。`pass.scratch`、`pass.bindings` 只能以 `count` 與索引讀取，越界即結束行程；`[.device]` 等陣列字面值在 debug build 會配置記憶體，以 `encodeAllocations` 檢查（見[測試](#測試)）。每次 dispatch 可各用一個 `Metal4ComputeKernel`，`size` 為該次寫入的紋理（如 `pass.scratch[0]`）。
- **跨 hook 的紋理**：`savedTexture` 把輸出存成該名稱，hook 的畫面不變、尺寸不受限，之後（含其他 hook）的節點以 `bindings` 綁定（`pass.bindings` 依其順序，尺寸在 `context.bindings`），同 mpv 的 `//!SAVE` 與 `//!BIND`。名稱與 Flow、使用者 shader 及其他模組共用，Flow 不加前綴：同 id 與 Property 名稱，以模組 id 為前綴（如 `com.example.hello.STATS`）。
- **參數**：`properties` 列出的 Property 值在 `context.properties`（同 MCP 的 JSON：整數的 `double` 可能讀成 `.int`，用 `value.double` 取數值），改變時重新 `configure`。只能列 Flow 已有的 Property（見 [Property](properties.md)），模組無法定義自己的。
- **`configure` 到 `encode`**：`configure` 的決定（如讀到的 Property、選的模式）存在節點上，以 `Atomic` 等保存；`configure` 可能在舊的 plan 仍在 `encode` 時執行，舊 plan 因此可能讀到新值，模式改變 scratch 的數量時以 `pass.scratch.count` 判斷是哪一個 plan。
- **資源**：自己的 buffer 與 texture 放進 `residencySet` 回傳的 residency set；每幀的常數以 `pass.storeUniform(value, at: offset)` 寫進 `pass.uniforms`（`pass.uniformLength` bytes，offset 須依 shader 的 struct 對齊，超出範圍或未對齊即結束行程），在 `pass.uniformAddress` 綁定（如 `table.setAddress(pass.uniformAddress, index: 0)`）。
- **幀資訊**：`pass.storeFrameInfo(at: 0)` 在 uniforms 的該 offset（16 的倍數）寫入 `FlowFrameInfo` 的 `Metal4NodePass.frameInfoLength` bytes（來源尺寸、幀數、亂數等，見 SDK 的 `Shaders/Include/Flow/ShaderABI.h`），shader 以 `#include "Flow/ShaderABI.h"` 讀取型別 `flow::FlowFrameInfo`。
- **釋放**：停用後到 Flow 放開節點之前仍可能被呼叫；Flow 在主執行緒、GPU 用完之後放開它。

### Rust

crate `flow-module-sdk` 的 trait 對應上述的 Swift 協定，命名依 Rust 慣例（`MediaSourceFactory`、`register_media_source`、`PcmFormat`）；API 文件以 `cargo doc -p flow-module-sdk --features flow-module-sdk/testing --open` 開啟。前面的 `hello://` 模組：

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

上述的 `InvertNode`，shader 放在專案根目錄的 `Shaders/Invert.metal`，由 `flow-module build` 編成 `Contents/Resources/<library>.metallib`（見[建置與打包](#建置與打包)）：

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

    // 主執行緒：回傳輸出的規格；回傳錯誤即略過這個節點。
    fn configure(&self, input: &NodeSpec, _context: &NodeContext) -> Result<NodeTextures, ModuleError> {
        Ok((*input).into())
    }
}

impl Metal4ShaderNode for InvertNode {
    // 任一執行緒，可能同時：建立 pipeline state；同一個 device 只建一次。
    fn prepare(&self, device: &ProtocolObject<dyn MTLDevice>) -> Result<(), ModuleError> {
        self.kernel.prepare(device, || self.host.make_shader_library(device, None))
    }

    // Render 執行緒，每幀：不可阻塞或配置記憶體。
    fn encode(&self, encoder: &ProtocolObject<dyn MTL4ComputeCommandEncoder>, pass: Metal4NodePass<'_>) {
        self.kernel.dispatch(encoder, pass.output, |table| {
            table.set_texture(pass.input.texture, 0);
            table.set_texture(pass.output, 1);
        });
    }
}
```

- **註冊**：`USES` 預設為 `Capability::ALL`，要排除某些或加上 `x-` capability 時才覆寫；id 以 `host.component_id("source")` 組成。
- **節點**：規則同[上述](#display-graph-節點)，以 `register_display_node` 註冊。`dispatch` 的 `table` 以 `set_texture`、`set_address`（如 `pass.uniform_address`）綁定，索引須小於 `Metal4ComputeKernel::new` 給的數量，否則 panic。`pass.scratch` 為紋理的 slice，`pass.bindings` 以 `get`、`iter` 讀取。
- **Uniforms**：`encode` 取 `mut pass`，以 `pass.store_frame_info(0)` 寫入 `FlowFrameInfo`，`pass.store_uniform(offset, &value)` 寫入自己的常數（`#[repr(C)]` 的型別）；超出 `pass.uniform_length()` 或未對齊即 panic。
- **Metal 型別**：crate re-export 已開節點所需 feature 的 `objc2`、`objc2_metal`、`objc2_foundation`；用到其他 Metal API 時才自行依賴 `objc2-metal` 0.3.2 以上並開所需的 feature。
- **錯誤**：回傳 `ModuleError`（如 `ErrorCode::RESET_REQUIRED`），顯示為 `訊息 (代碼)`；其他 `std::error::Error`（含 Metal 回傳的 `NSError`）以 `?` 轉為 `ErrorCode::FAILED`。`ModuleError` 本身不是 `std::error::Error`，在回傳 `Box<dyn Error>` 的函式中以 `.map_err(|error| error.to_string())` 轉換。
- **Panic**：callback 中的 panic 不會越過邊界，該呼叫以 `ErrorCode::FAILED` 失敗；不可設 `panic = "abort"`，否則 panic 直接結束 Flow。
- **執行緒**：factory、media source 與節點須為 `Send + Sync`，factory 建立的物件須為 `Send`，其方法同一時間只有一個呼叫；demuxer 要從其他執行緒中止阻塞的讀取時實作 `canceller`。
- **Flow 的物件**：Flow 傳入的 `HostMediaSource`、`MediaOpener`、`FrameSink` 在其 demuxer 或 decoder 釋放前有效，之後 `read`、`open` 以 `ErrorCode::REVOKED` 失敗，其餘不做事；`MediaOpener` 開啟的 source 有效到 drop 為止；`PcmSink` 只借給 `decode` 與 `drain`。
- **Packet**：demuxer 以 `host.share_bytes(data)` 與 `Packet::new` 交出 packet，Flow 用完即釋放 `data`；decoder 要在 `decode` 之後使用 bytes 時呼叫 `packet.retain_bytes()`。`share_bytes`、`make_reference` 只能在 Flow 的呼叫中使用，否則 panic；在模組自己的執行緒上改用 `unsafe` 的 `share_bytes_unchecked`、`make_reference_unchecked`，並確保 Flow 仍持有模組的物件。
- **畫面**：`PixelBuffer` 依 CF 規則持有 `CVPixelBuffer`（`from_create_rule`、`from_get_rule`）。

## 測試

`FlowModuleSDKTesting` 的 `TestHost` 是假的 Flow：它像 Flow 一樣載入、啟用模組並呼叫元件，所以不用開 Flow 就能測：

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

- `TestHost(HelloModule.self)` 直接呼叫模組的入口；模組 id 取自測試檔以上第一個 `flowmodule.json` 的 `id`，所以 manifest 與程式的 id 不一致時 `activate` 失敗。不在 package 裡時以 `moduleID:` 指定。C target 的測試用 `TestHost()`，呼叫測試行程匯出的 `flow_module_v0`。
- `capabilities` 可模擬較舊、缺少某些 capability 的 Flow；`storage` 為 `storageDirectory()` 的資料夾；`resources` 為 `resourcesDirectory()` 回傳的資料夾：`FlowMetalLibrary` 編的 metallib 在模組 target 的 `Bundle.module.resourceURL`（測試以 `@testable import` 取得；模組本身不要用 `Bundle.module`）。
- `mediaSource("source")`、`demuxer(_:)`、`videoDecoder(_:)`、`audioDecoder(_:)`、`subtitleDecoder(_:)`、`displayNode(_:)` 以不含模組 id 的名稱取得註冊的元件，`mediaSources` 等為全部；`open(_:)` 同 Flow 依 scheme 選 media source。decoder 會記錄輸出的幀、PCM 與字幕事件；`logs` 是模組寫的 log。
- `render` 在 GPU 上跑一次節點並讀回輸出（需 Metal 4，以 `.enabled(if: TestDisplayNode.supportsMetal4)` 略過）：`TestImage` 為 `rgba16Float` 的輸入，`hook` 取自 descriptor，`scaledSize` 預設為輸入的尺寸，`properties` 與 `bindings`（依名稱）為 `configure` 收到的值；`encode` 沒有寫滿 `rgba16Float` 的輸出即失敗。
- `encodeAllocations` 回傳一次 `encode` 在該執行緒配置記憶體的次數，應為 0；GPU 不執行。Metal 本身的配置也計入，其 debug layer（`MTL_DEBUG_LAYER`）每次呼叫都配置，量測時關閉。
- 要指定紋理時，`configure` 後以 `run(input:textures:)` 跑一次 pass 並取得輸出的紋理：`output` 取代新建的輸出（如尺寸不同的 drawable，需 `shaderWrite`），`uniforms` 取代 Flow 給的 256 bytes（shared 的 `MTLBuffer`）以檢查 `encode` 寫入的值，兩者須在系統預設的 `MTLDevice` 上；`bindings`、`headroom`、`frameInfo` 為 `pass` 的對應值。`encodeAllocations(input:textures:)` 接受同樣的參數。
- 檢查有沒有洩漏：`retire()` 並放開所有物件後，`isDestroyed` 應為 `true`，`liveReferences` 應為 0。

Rust 的 `TestHost` 在 crate 的 feature `testing`，名稱同上（`media_source("source")`、`open`、`logs`、`live_references`、`is_destroyed` 等）。範本已在 `[dev-dependencies]` 開啟它，測試放在 `tests/`（`crate-type` 含 `rlib`）：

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
- 節點只有 `configure`、`prepare`、`set_quality`，不在 GPU 上執行 `encode`。

## 建置與打包

| 指令 | 作用 |
| --- | --- |
| `flow-module build` | 依 `Package.swift`、`Cargo.toml` 或 `CMakeLists.txt` 建置 arm64 release 並打包為 `.build/flow-module/<id>-<version>.flowmodule` |
| `flow-module verify <檔案>` | 以 Flow 安裝時的規則檢查 `.flowmodule` 或解開的 bundle |
| `flow-module run` | 建置後以 `--module` 開一個新的 Flow（見[啟動參數](cli.md#flowapp-的啟動參數)），Flow 結束後返回 |
| `flow-module install <檔案>` | 在 Flow 開啟 `.flowmodule`，確認後安裝（同在 Finder 開啟） |
| `flow-module pack --binary <dylib> --manifest <flowmodule.json>` | 以其他方式建置時打包 |
| `flow-module test <檔案>` | 以 Flow 的載入器檢查模組 |
| `flow-module checksum <檔案>` | 印出 SHA-256 |
| `flow-module --version` | 印出它依循的 SDK、ABI 與 capability |

- 有多個 dynamic library 時，`build` 以 `--product` 指定（SwiftPM 的 product、Rust 的 library、CMake 的 target）；SwiftPM product 各 target 的 metallib（`FlowMetalLibrary` 編的）放進 `Contents/Resources/`。
- Cargo 與 CMake 專案根目錄的 `Shaders/*.metal` 由 `build` 編成 `Contents/Resources/<library>.metallib`（`<library>` 為 dylib 去掉 `lib` 的名稱，如 `hello`），include path 同 `FlowMetalLibrary`：Flow 的 Shader ABI 標頭與 `Shaders/Include/`。CMake 建置在 `.build/cmake/`。
- `--output` 指定輸出路徑；`--resources <資料夾>` 放進 `Contents/Resources/`；`--framework <dylib>`（可重複）放進 `Contents/Frameworks/`，以 `@loader_path/../Frameworks/` 連結。
- `run` 也接受已打包的 `.flowmodule`；`run` 與 `install` 以 `--app` 指定 Flow.app。
- 打包時自動以 `codesign -s -` 重簽並執行 `verify`。
- `test` 檢查任何模組：載入與啟用、Flow 不因 capability（須列在 `uses`）、id（須以模組 id 加 `.` 開頭）或重複而拒絕註冊、停用後再啟用註冊相同的元件、`retire` 後 `FlowModule.destroy` 執行（模組未殘留自己的 `FlowRef`）、manifest 的 `requires` 不合時不載入，以及各節點以 64×64 放大到 128×128 的輸入 `configure` 與 `prepare` 不失敗。`--spec` 改跑 `SDK/conformance/SPEC.md` 的情境，供各語言 SDK 的作者檢查 SDK：模組須實作其標準範例（含其觀測函式）。
- `test` 呼叫的 `flow-module-conformance` 依賴 Flow 的程式碼，不隨 `flow-module` 發行：在 Flow 的 checkout 以 `swift build --package-path Modules/External --product flow-module-conformance` 建置，放在 `flow-module` 旁、PATH 中或以 `--runner` 指定；預設跑該 checkout 的 `SDK/conformance/scenarios/`，`--scenarios` 另指資料夾，`--scenario <名稱>`（可重複）只跑指定的情境。

`verify` 檢查以下各項；Flow 以 `--module` 載入時只檢查 `abi` 與 `requires`，自行打包的 bundle 發布前請先跑 `verify`。

- manifest 有效，id 合規則。
- binary 為 arm64、最低 macOS 版本不高於本機，且匯出 `flow_module_v<abi>`；`abi` 與 `requires` 為 Flow 支援的。
- 系統以外的依賴都在 `Contents/Frameworks/`，以 `@loader_path` 連結且 install name 不重複；symlink 不指到 bundle 外。
- 每個 dylib 都有完整的簽章（ad hoc 即可）。
- `Contents/Resources/` 的 `.metallib` 為一般檔案且是 Metal library。
- zip 內沒有絕對路徑、`..`、重複名稱或 symlink 之下的項目。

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

manifest 的 capability 以字串表示，如 `media.source`、`video.decoder`，對應 Swift 的 `Capability`。不認得的鍵會被忽略。

## `.flowmodule`

一個 zip，根目錄為 `Contents/`：

```
Contents/
├── flowmodule.json
├── MacOS/<binary>.dylib   # 模組本體，此目錄只能有一個 dylib
├── Frameworks/            # 自帶的 dylib（選用）
└── Resources/             # 資源（選用）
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

## 版本

- **ABI**：`flow_module_v<major>` 的 major，只在破壞性變更時遞增，與 Flow 的版本無關。
- **Capability**：新功能以新的 capability 加入，舊模組不受影響；`x-` 開頭的不保證穩定。
- **SDK**：`flow-module-sdk` 的 major 等於 ABI major，minor 隨新增的 capability 或 product（如 plugin）；以 `from:` 引用即可取得同一 ABI 的更新。Rust SDK（crates.io 的 crate `flow-module-sdk`、`flow-module-sdk-sys`）的版本規則相同，但 Cargo 把 0.x 的 minor 視為不相容，ABI 0 期間須手動改版本取得新 capability。
- **Shader 標頭**：SDK 的 `Shaders/Include/Flow/` 與 Flow 的相同，`FLOW_SHADER_ABI_MAJOR` 只表示原始碼的相容；`FlowFrameInfo` 只追加欄位，舊的 Flow 未提供的欄位讀為 0。
- **`flow-module`**：與 Flow 同版本發行，請使用與目標 Flow 相同的版本；`verify` 回報缺少 capability 時列出它支援的，可能只是工具太舊。

## 常見問題

- **`'Flow/ShaderABI.h' file not found`**：target 少了 `exclude: ["Shaders"]`，SwiftPM 自行編譯了 `.metal`。
- **`Display Graph shaders need Xcode's Metal Toolchain`**：安裝 Xcode 後執行 `xcodebuild -downloadComponent MetalToolchain`。
- **Console 出現「Class … is implemented in both」**：多個模組都靜態連結 SDK 時會出現，不影響運作。
- **以本機的 SDK 開發**：建立名為 `flow-module-sdk` 的 symlink 指到 Flow 的 `Packages/ModuleSDK`，以 `.package(path: "../flow-module-sdk")` 取代 URL 的依賴；本機依賴以資料夾名稱為 package 名稱，`.product(name:package:)` 不必改。CMake 專案把 `FetchContent_Declare` 的 `GIT_REPOSITORY … GIT_SHALLOW TRUE` 換成 `SOURCE_DIR ${CMAKE_CURRENT_LIST_DIR}/../flow-module-sdk`。Rust 專案在 `Cargo.toml` 加 `[patch.crates-io]` 的 `flow-module-sdk = { path = "<Flow>/SDK/rust/flow-module-sdk" }`。
