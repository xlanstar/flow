# 模組

> 模組模型、Module API，以及各模組的實作。總覽見 [`architecture.md`](../architecture.md)。

## 模組模型

內建的實作（解碼器、runtime、輸出）皆為第一方模組：原始碼位於 `Modules/`，靜態連結進 App，由 composition root 組裝；App 以外的模組見[外部模組](#外部模組)。

```swift
// Packages/Composition/Sources/FlowComposition/FlowModules.swift：唯一知道用了哪些實作的地方
import FlowAVAudio
import FlowFFmpeg
import FlowFile
import FlowLibass
import FlowMetal
public import FlowModuleHost
import FlowVideoToolbox

@_spi(Benchmark) public enum FlowModules {
    public static let all: [ModuleEntry] = [
        ModuleEntry(FileModule.self),
        ModuleEntry(FFmpegModule.self),       // 替換：改這行與對應 import（另加一行 package 依賴）
        ModuleEntry(VideoToolboxModule.self),
        ModuleEntry(AVAudioModule.self),
        ModuleEntry(MetalModule.self),
        ModuleEntry(LibassModule.self),
    ]

    static func external() -> [ExternalModule]  // 外部模組的來源（見「外部模組」）
}
```

- **FlowPlayer**：`FlowComposition` 以 `FlowPlayer` 組裝 `ComponentStore`、`PlayerController`、`ModuleHost`、`PlayerSession` 與 `SettingsFile`，皆不對外公開。App 只用 `init(vocabulary:settingsDirectory:safeMode:)`（套用設定檔後啟用 `FlowModules.all` 與外部模組，見[啟用與停用](#啟用與停用)、[安全模式](#外部模組)，並以 `frontend` 擁有者登記前端的 `FrontendVocabulary`）、`api`（`PlayerAPI`）、`settings`（`UserSettings`，見[設定](player-api.md#設定)）、`moduleInstaller`（`ModuleInstaller`，見[安裝](#安裝)）、`crashNotices`（見[復原](#復原)）、`makeVideoView()`、`attach(_:)`（進行中開始的 load 會等它完成；失敗拋 `PlayerError`）、`shutdown()`，公開 API 不含 Kernel 型別；指定模組、`EngineConfiguration` 與必要元件（`required`）的 init（不讀設定檔）及 `FlowModules` 只以 `@_spi(Benchmark)` 開放；影片 view 由 `PresenterFactory.makeSurface()` 提供，App 與 composition root 都不需知道 presenter 型別。Benchmarks 經同一個 `FlowPlayer` 組裝，量到的就是發行的。
- **`ModuleEntry`**：`ModuleEntry(Type.self)` 以型別的 `id`、`name` 與 `init()` 建立；需要執行期資料的模組用 `ModuleEntry(id:name:make:)`，由 closure 建立。`make` 不拋錯，失敗由 `activate` 拋出，存於 `Status.failure`。
- **替換**：同一介面的實作可互換，改模組名稱與 import 即可；依賴某 runtime 的模組需隨該 runtime 一起替換。
- **儲存**：`ComponentStore` 以單一儲存記錄各種元件與其擁有者，依註冊時的協定區分，`components(_:)` 依偏好順序取出；撤銷、`missing(_:excluding:)` 都依同一份儲存。runtime 依 `RuntimeID` 唯一，重複註冊拋 `RegistrationError.duplicate`，`runtime(_:)` 依 id 查詢。每次變更（註冊、撤銷、偏好順序）後通知 `observe(_:)` 的觀察者，如 `PlayerSession` 依 media source 更新 `playback.schemes`。
- **偏好順序**：`ModuleHost` 依清單順序把各模組的 `RegistrationOwner` 加到 `ComponentStore.owners` 最後（[外部模組](#外部模組)依其位置），同級實作依 owner 的位置、再依註冊先後排序（見[解碼策略](engine.md#解碼策略)）。`ComponentStore` 以 `add(_:at:)`（`.first`、`.last`、`.before`、`.after`）、`setOrder(_:)` 與 `remove(_:)` 調整位置；`RegistrationOwner` 只以 `id` 比對。
- **必要性**：依元件種類判斷，不分模組。`ComponentKind.required`（media source、demuxer、video decoder、presenter、display runtime）缺一不可；audio decoder、audio output、字幕 decoder 與 renderer、image renderer 缺少時只少對應的軌或功能（見[播放規則](../codecs.md#播放規則)），例如沒有音訊輸出時影片照常播放。`ModuleHost.activateAll()` 不拋錯，啟用失敗的模組只記 log 並維持停用，原因存於 `Status.failure`；`FlowPlayer` 隨後以 `ComponentStore.missing(_:)` 檢查，缺少必要元件時拋 `ModuleHostError.missingComponents` 並附各模組的失敗原因。`ModuleHost.setEnabled(false, module:)` 先以 `missing(_:excluding:)` 試算，會讓必要元件無人提供時拋 `.wouldLeaveMissing` 且不停用。
- **in-process**：模組不使用 ExtensionKit／XPC；完整 SwiftUI、直接呼叫框架 API、熱路徑零開銷。執行使用者腳本的模組（VapourSynth 的 Python、`.vpy` 與 plugin）同樣與 Flow 同進程，崩潰無法隔離（ADR 28）。
- **Library validation**：App 內的程式碼（含 FFmpeg、FriBidi framework）以同一身分簽章；App 以 `com.apple.security.cs.disable-library-validation`（`Apps/FlowMac/FlowMac.entitlements`）停用 library validation，可在行程內載入使用者以 Homebrew 安裝、非 Flow 簽章的 dylib，仍啟用 Hardened Runtime（不接受 `DYLD_*` 環境變數）。

> 不提供 Script（JavaScript）：帶來額外 runtime 與維護負擔。

### 啟用與停用

`FlowPlayer` 不開放 `ModuleHost`，前端經 `PlayerAPI` 的 Property 操作（見 [`properties.md`](../properties.md#模組)）：

- **識別**：`FlowModule.id` 為穩定字串（`dev.lanstar.flow.<名稱>`，此前綴保留給第一方），`name` 為顯示名稱；改型別名稱不影響設定。
- **Property**：`FlowComposition` 以自己的 `VocabularyRegistrar`（擁有者 `modules`）登記唯讀 `modules.list`（`PlayerModule`）與可保存的 `modules.disabled`（模組 id 陣列），核心不讀它們；MCP 的 `status` 與 `set` 由目錄產生，不另寫。
- **啟動**：`FlowPlayer.init` 先登記這兩個 Property，以 `SettingsFile.start()` 同步套用 `settings.json`，再以 `modules.disabled` 建立 `ModuleHost` 並加入[外部模組](#外部模組)；`activateAll()` 不建立停用的模組，先啟用內建、再啟用外部模組。仍缺必要元件時同樣先內建、再外部模組，依序試啟用停用的模組，只保留補上缺少種類者；因此載入時崩潰而停用的外部模組，在內建模組補得上時不再載入。設定檔的問題在模組啟用後才記 log，模組的設定因此不被記為不明的鍵。
- **套用**：`FlowPlayer` 觀察 `modules.disabled`，以 `ModuleHost.setDisabled(_:)` 依差異先啟用、再停用，結果與順序無關（如一次對調同一種類的兩個提供者）；`.wouldLeaveMissing` 時模組維持啟用、只記 log，`ModuleHost.Status` 仍記為停用，原因由 `onlyProviderOf`（以 `missing(_:excluding:)` 試算，每次讀取時重算）呈現。每次啟用或加入模組後（含 `activateAll()`、`add(_:at:)`），這類模組在其他模組補上該種類時隨即停用；同一種類有多個時保留偏好順序在前者。每次之後發布 `modules.list`，並以 `SettingsFile.revalidate()` 依新的 Property 目錄重新檢查上次解析的設定檔，不重新讀取或套用：可保存的 Property 登記時即以設定檔的值起始（見[分層](player-api.md#commandproperty-系統)）。
- **設定視窗**：「模組」頁面依 `modules.list` 列出開關，經 `UserSettings` 寫入 `settings.json` 的 `modules.disabled`；`onlyProviderOf` 不為空且未停用的模組開關停用並顯示原因，`needsRestart` 的模組開關停用；有這類模組時頁面上方顯示「重新啟動」按鈕，App 結束後由背景的 shell 等原程序結束再開啟 Flow，不會同時有兩個 Flow 爭用引擎的裝置與 MCP port。
- **播放中**：`PlayerSession` 觀察 `ComponentStore`，每次變更（註冊、撤銷、偏好順序）後在已載入媒體的 `PipelineCommandQueue` 排入一次改選，與換用、格式變更、字幕切換依序執行，輪到前的變更一併處理；載入中的變更在載入完成後處理。改選使各元件成為此時載入會選的實作：依同樣的排序，略過對該媒體失敗過的；factory 以 id、runtime 以實例對照。停用使用中的模組時改用其他模組；重新啟用或調整順序使偏好的模組補上時改回，結果與重新載入相同。沒有變的種類不重建。各種類的換用：
    - media source 與 demuxer：沒有原地換用的方式。可能選出其他實作時（media source 依偏好順序嘗試，只看使用中的及其前者；demuxer 先依 probe 分數排序，看全部），在背景重新開啟；選出的與使用中的相同時沿用，否則從播放位置（seek 中為其目標；`ended` 時同 `play` 從頭）重新載入：保留 `sub.track`、`playback.paused` 與媒體的 Property，狀態同載入經 `loading`，並發出 `fileLoaded`。無法重新開啟時，使用中的仍註冊則沿用，否則播放失敗；重新開啟期間又有變更時捨棄結果，由下一次改選處理。
    - presenter 與 display runtime：同載入時的 `DisplayOutput.prepare`，以保留的 surface 重新建立 presenter，或以同一 presenter 重新配對（見 [Runtime 介面](rendering.md#runtime-介面)）；先解除原本的繫結，影片繫結到新的配對並從播放位置重新解碼（暫停時亦顯示該位置的幀）。新的 runtime 不接受影像解碼器的輸出排列、或需要的幀數較多（且解碼器以 `heldFrames` 為 pool 上限）時，一併改選影像解碼器；有 Frame Graph 時依新的 runtime 重建（見 [Frame Graph](rendering.md#frame-graph)）。
    - 影像與音訊解碼器：沿用 fallback 的換用（見[解碼策略](engine.md#解碼策略)），原本的不記為失敗。
    - 音訊輸出：沿用格式變更的換用，建立新的輸出、PCM ring 與解碼器（見[音訊圖](audio.md#音訊圖)）；只有解碼器不同時只換解碼器。
    - 字幕解碼器與 renderer：沿用字幕軌切換，以此時註冊的 factory 重新播放同一軌（見[軌道選擇](subtitles.md#軌道選擇)）；重新配對的 runtime 沒有 `overlay` 步驟時同沒有 renderer（見 [Runtime 介面](rendering.md#runtime-介面)）。
    - image renderer：縮圖釋放自己的 pipeline，進行中的請求以原元件做完，下一個請求以此時的元件重新開啟（見[縮圖](engine.md#縮圖)）。
    - 缺少的種類：依[必要性](#模組模型)，必要種類無法停用；選用種類沒有可用的實作時，停用對應的軌或功能（同[播放規則](../codecs.md#播放規則)）：音訊停止、影片照常播放，字幕關閉並寫入 `sub.track`；重新啟用後到下次載入（字幕為切換字幕軌）才恢復。

### 外部模組

App 以外的模組（如執行期載入的第三方模組）由其來源描述為 `ExternalModule`（`FlowModuleAPI`：id、名稱、版本、來源、建立 `FlowModule` 的 closure、偏好位置 `ModulePlacement`），外部模組的實作因此不依賴 Kernel；`FlowComposition` 包成 `ModuleEntry`（`isFirstParty` 為 `false`），各來源的模組由 `FlowModules.external()` 交出。

- **加入**：`FlowPlayer` 啟動時在 `activateAll()` 之前以 `ModuleHost.add(_:at:activate:)` 依序加入、不啟用，由 `activateAll()` 在內建模組之後啟用（外部模組因此搶不到內建 runtime 的 id），內建模組補不上時，停用的外部模組也能補上缺少的必要種類；執行中安裝的以 `add(_:at:)` 加入並啟用，不必重新啟動；位置同 `ComponentStore.Position`，`modules.list` 依偏好順序。依 `modules.disabled` 啟用，`setDisabled(_:)` 記下的停用也適用於之後才加入的模組。重複的 id（`.duplicateModule`）與外部模組使用 `dev.lanstar.flow.` 前綴（`.reservedID`）被拒絕，啟動時只記 log 並略過。
- **不移除**：dlopen 的 Swift image 無法安全卸載，同一模組的新舊版本也不能同時載入；解除安裝與升級以 `ModuleHost.retire(_:)` 停用 slot 且不再啟用（必要元件的唯一提供者如停用般保留到其他模組補上；第一方模組拋 `.firstParty`），`PlayerModule.needsRestart` 標示重新啟動後生效。slot 停用後呼叫一次 `ExternalModule.retire`，讓來源釋放載入時建立的資源；結束 Flow 時不呼叫。
- **安全模式**：啟動時按住 ⇧ 或以 `--safe-mode` 啟動，`FlowPlayer.init(safeMode:)` 不加入任何外部模組，也不改 `modules.disabled`；供外部模組使啟動崩潰時復原（見[復原](#復原)）。

第三方模組以 C ABI 在行程內載入，不限語言：

- **分工**：`flow_module.h`（正本為 `SDK/abi/flow_module.h`，副本在 `Packages/ModuleSDK` 的 C target `FlowModuleABI`）為 ABI，同一 package 的 `FlowModuleSDK` 為作者端的 Swift SDK（見 [SDK](#sdk)）；`FlowModuleFormat`（`Packages/ModuleTools`）讀取並驗證 manifest 與 `.flowmodule`；`FlowExternal`（`Modules/External`）列出並載入 `.flowmodule`，把 vtable 包成 `FlowModuleAPI` 的協定並交出 `ExternalModule`，另含[安裝](#安裝)與[復原](#復原)。`FlowModuleAPI` 重構時需跟著改的只有 adapter。
- **來源**：`FlowModules.external()` 列出 `Installed Modules/`（見[保存位置](../settings.md#保存位置)）各 `<id>/receipt.json` 的 `active` 版本（bundle 為 `<id>/<version>/`，依 `added` 排序），再加上啟動參數 `--module <目錄>` 的 bundle（可重複，只在該次執行，取代同 id 的已安裝模組）；id、名稱、版本與 `placement` 取自 manifest，來源取自 receipt 的 `source`（`--module` 為 `development`），不載入程式碼。安全模式不列出。
- **入口**：每個 major 一個符號 `flow_module_v<major>(const FlowHost *, FlowModule *, FlowError *)`，Flow 取自己支援的最新者。`FLOW_MODULE_ABI_MAJOR` 與 Flow 的版本脫鉤，只有破壞性變更才遞增，manifest 的 `abi` 即它；0 為預覽，可任意變更。
- **能力**：major 凍結後新增的能力以 capability 字串表示（`<領域>.<元件>[.<功能>]`，header 以 `FLOW_CAP_*` 提供；`x-` 前綴者不受穩定承諾）。Flow 在 `FlowHost`、模組在 `FlowModule.uses` 列出，只有兩者皆有的元件可註冊，其餘回 `FLOW_ERROR_INCOMPATIBLE`；manifest 的 `requires` 有 Flow 缺少的 capability 時不載入。
- **結構**：每個結構以 `uint32_t size` 開頭，只在結尾追加欄位；vtable 為 `size`、`ctx`、函式指標與 `destroy`，未提供的函式為 `NULL`，runtime 的節點介面（`runtime_interface`）例外，共用節點的 `ctx` 與 `destroy`。只用固定寬度的型別、`FlowStr`、`FlowTime`、CF 物件、Metal 物件與外部標準的數值（FourCC、H.273、FFmpeg 的 codec 名稱），header 可以 C11、C++ 與 Objective-C（ARC 與否）編譯。Metal 物件在 Objective-C 下為 `__unsafe_unretained id<MTLDevice>` 等，其餘語言為 `void *`，皆為借用（+0）；Swift 匯入為 `Unmanaged<any MTLTexture>` 欄位與 `any MTLDevice` 參數。Flow 只讀模組所寫結構 `size` 以內的欄位，其餘視為 0。
- **所有權與執行緒**：參數只在呼叫期間有效；CF 物件依 CF 規則；Swift error 與 C++ exception 不越過邊界。每個函式沿用 `FlowModuleAPI` 對應方法的執行緒與阻塞規則。
- **載入**：`ExternalModule.make` 只建立 `NativeModule`，`activate` 時才以 `RTLD_LOCAL` `dlopen` binary 並呼叫入口，停用的模組不載入（啟動時試它補上缺少的必要種類除外）；失敗皆拋出。image 與入口的結果保留到行程結束，入口每個行程只呼叫一次，之後每次啟用只呼叫 `FlowModule.activate`。`ExternalModule.retire` 之後該 binary 在此行程不再啟用（`.retired`；升級的新版本在另一個路徑，照常載入），啟用中的先 `deactivate`，Flow 放開該模組的 factory、它們建立的物件與 `FlowRef` 後，在任一執行緒呼叫 `FlowModule.destroy` 一次；模組交給 Flow 的 CF 物件（如 pixel buffer）可能在其後才釋放。`activate` 的耗時記入模組的 log。
- **元件**：`FlowComponentRegistry` 把 media source、demuxer、影像、音訊與字幕 decoder 的 vtable 包成 `FlowModuleAPI` 的 factory，交給該次啟用的 `ComponentRegistry`；停用後回 `FLOW_ERROR_REVOKED`。元件與節點的 id 與 Flow、其他模組共用同一個命名空間，須以 manifest 的 id 加 `.` 開頭，否則回 `FLOW_ERROR_FAILED`。被拒的訊息說明修法：capability 分 Flow 缺（`Flow lacks …`）與模組的 `uses` 缺（附各 SDK 的寫法），`size` 只涵蓋 `ctx` 時要求設為 `sizeof`；`NativeModuleError` 以小寫的 `FLOW_ERROR_*` 名稱顯示代碼（`message (incompatible)`）。factory 在 Flow 與它建立的物件都放開後才 `destroy`，註冊失敗時由模組保留。
- **節點**：`register_display_node`（`display.node`）註冊 Display Graph 的 `ShaderNode`。`FlowDisplayNode` 帶 `descriptor`（`NodeDescriptor` 的 JSON：鍵同 Swift 名稱，只有 `hook` 必要，hook 名稱同 `Hook.description`）、`configure`（輸入為 `FlowNodeSpec`，`NodeContext` 為 JSON，Property 的值同 MCP 的編碼；輸出為 `FlowNodeTextures`：輸出的 `FlowNodeSpec` 與 Flow 預留 32 個的 `FlowScratchTexture`，格式皆為 `FLOW_TEXTURE_FORMAT_*`）與 `set_quality`；每幀的介面依 runtime 而異，由 `runtime_interface` 帶入，未知的 runtime 回 `FLOW_ERROR_INCOMPATIBLE`。
    - **`metal4`**：另需 `display.node.metal4`，介面為 `FlowMetal4Node`（`prepare`、`encode`、`residency_set`）。`FlowExternal` 依賴 `FlowMetal`，包成 `Metal4ShaderNode`：每幀在堆疊組 `FlowMetal4NodePass`（scratch 紋理直接指向 `Metal4NodePass.scratch` 的陣列），Render 執行緒上不配置（`DataPlaneAllocationTests`）；`FlowFrameInfo` 附長度。`prepare` 失敗即記下，之後該節點的 `configure` 拋錯，只略過它，不使同一次編譯的其他節點一併消失；同一實例不重試。
    - **Sampler**：descriptor 的 `isSampler` 為 true 時改需 `display.sampler.metal4`（不需 `display.node.metal4`），介面為 `FlowMetal4Sampler`：`prepare` 填入 `FlowMetal4SamplerFunction`（模組持有到 `destroy` 的 `MTLLibrary`、`[[visible]]` 函式的名稱與選用的 function constants），`encode` 每幀收 uniforms、headroom 與此 plan 的狀態，不配置。`FlowExternal` 包成 `Metal4SamplerNode`，同內建 sampler 以 static linking 連入 `flow_display`（見 [DisplayRuntime](rendering.md#displayruntime)）；`functionKey` 為節點 id 加實例參數的 JSON（固定節點為空），模組對同一組須給同一函式。library 不在 Flow 的 device 上、缺 library 或名稱、library 沒有該函式（不是 `[[visible]]` 的不列在 `functionNames`）即 `prepare` 失敗，只略過該節點（PSO 建立失敗則使整個 pipeline 不帶節點，且每次重新編譯都再試）；pipeline 快取不清除，故每組參數各留一組 PSO 到行程結束；Metal 連結時不檢查簽名，故以 `FLOW_SAMPLER` 在編譯期檢查。以其他 Metal toolchain 版本或 target 編出的 metallib 也能連入。
    - **狀態**：雙方都列出 `display.node.state` 時，`configure` 可在 `FlowNodeTextures.state` 交回此 plan 的狀態（與釋放它的 `state_release`），adapter 包成 `NodeTextures.state`，每幀放進 `FlowMetal4NodePass.state`（sampler 為 `encode` 的 `state`）；`configure` 失敗時 Flow 不取。`state_release` 同節點的釋放，在主執行緒、GPU 用完持有它的 pipeline 的幀之後，且在節點的 `destroy` 之前（釋放的項目持有節點）。
    - **釋放**：節點的 `destroy` 在主執行緒，停用後到 `destroy` 之前仍可能被呼叫。Render 執行緒可能放開最後一個參照（slot 的資源），故 adapter 的 `deinit` 把註冊時配置的項目推進 lock-free 堆疊，由主執行緒 run loop 的 source 釋放，不配置、不在 Flow 程式碼上鎖；source 清空項目所持的物件，推入者稍後才放開項目時也不在其執行緒釋放。`FlowModule.destroy` 在其後。
- **Property**：`register_property`（`vocabulary.property`）以 JSON 描述模組自己的 Property（name、type、default、savable、summary；`int`、`double` 可有 `minimum`、`maximum`，超出時取最近的值；`choice` 為 `choices` 之一的字串），`FlowExternal` 轉為 `PropertyDescriptor`，交給該次啟用的 `ModuleContext.vocabulary`，隨模組停用撤銷；名稱同元件 id 須以模組 id 加 `.` 開頭，描述無效時回 `FLOW_ERROR_FAILED`（`property: <原因>`），同名回 `FLOW_ERROR_DUPLICATE`。節點以 descriptor 的 `properties` 讀取，固定節點因此有開關與強度（同 `render.sharpen`）；Command、按鍵綁定與讀寫其他 Property 不在 ABI。
- **節點類型**：`register_node_type`（`node.type`）以 `FlowNodeType` 註冊 `NodeType`（見[節點類型與參數](rendering.md#節點類型與參數)），其節點的 runtime 為 `metal4`。`title`、`graph` 與 `parameters`（JSON，同 MCP 列出 `render.node-types` 的參數；`file` 不收）只在註冊時讀取，`FLOW_NODE_GRAPH_FRAME` 另需 `frame.node`，否則回 `FLOW_ERROR_INCOMPATIBLE`。`FlowExternal` 包成 `NativeNodeType`，先檢查 `parameterProblem`，有問題即回 `FLOW_ERROR_FAILED` 與原因，不交給註冊（其 `preconditionFailure` 只防內建類型的程式錯誤）。
    - **`make`**：在 main actor 以外、可阻塞、可同時，收正規化後的參數 JSON，經 Flow 的 `FlowNodeSink`（只在 `make` 期間有效）交出類型所屬圖的節點：`add_display_node` 同 `register_display_node` 檢查 capability、id 與 descriptor，`add_frame_node` 見下；圖不符回 `FLOW_ERROR_FAILED`，id 可在實例間重複。Frame Graph 每次建置都重新 `make`。`make` 失敗時已交出的節點照樣釋放。節點持有類型，類型的 `destroy` 在其節點之後；節點的釋放同上，在 Flow 不再使用該實例的節點後。
    - **`update`**：選用，只問 Display 的類型，在主執行緒收 `make` 交出的節點 `ctx` 與新參數，不阻塞，回 1 即沿用。`NodeContext` 的 JSON 帶實例的 `arguments`（固定節點為 `{}`）。
    - **Frame Graph 節點**：`add_frame_node`（`frame.node`）交出 `FlowFrameNode`（runtime、`runtime_interface`、`destroy`；沒有固定的 Frame 節點，也沒有品質層級）。`metal4` 另需 `frame.node.metal4`，介面為 `FlowMetal4FilterNode`：`pixel_formats`（`FLOW_PIXEL_FORMAT_*`，依偏好；Flow 不認得的略過，全不認得即拒絕）、`prepare`（背景、可阻塞，每段一次：收輸入的 `FlowStreamSpec`，即尺寸、排列、色彩與幀率；Flow 先把輸出填成輸入，模組只改不同處，HDR、幾何與時間格線取輸入的；失敗即略過該段）、`encode`（Frame Graph 的 task，一次一幀；`FlowMetal4FramePass` 帶輸入與輸出平面的紋理）與 `residency_set`（同在 task，每幀呼叫）。`FlowExternal` 包成 `Metal4FilterNode`，與內建的同在一段 `Metal4FrameSegment`（見 [Metal](#metal)）：IOSurface、command buffer、commit 與等 GPU 皆由段負責；pass 在堆疊組成，每幀不配置（`NativeFrameNodeTests`）。節點的 `destroy` 在主執行緒，段釋放之後。
- **資料平面**：`FlowRef` 即 Flow 計數的物件：`ref_make` 包住模組的 buffer，`Packet.owner` 原樣傳給 decoder。幀與 PCM 直接轉交 sink，除了 `ref_make` 與字幕事件的複製之外不配置（`DataPlaneAllocationTests`）；不是 IOSurface-backed 輸出格式的幀丟棄並記 log。
- **Host**：`module_id` 為 manifest 的 id；`log` 寫入 `FlowLog`，category 為模組 id；`storage_directory` 為 `ModuleContext.storage`；`resources_directory` 為 bundle 的 `Contents/Resources/`（如 metallib），沒有時失敗；錯誤訊息由 Flow 配置，Flow 傳入的 `FlowError` 由 Flow 釋放，模組傳給 Flow 的以 `error_clear` 釋放。

#### 復原

外部模組使 Flow 崩潰時，下次啟動停用它或提示使用者。`FlowExternal` 偵測，`FlowPlayer.crashNotices` 以 `CrashNotice`（`FlowSettingsAPI`）交給 App，`FlowUI` 的 `CrashNoticeModel` 依序以 alert 各顯示一次。

- **載入中**：`dlopen` 與 `activate` 之前把 id 與行程 id 寫入 `Installed Modules/.loading`（fsync），完成或失敗後刪除。下次啟動（安全模式除外）時仍在、且寫入的行程已結束（不是同時開著的另一個 Flow 正在載入），即把該 id 寫入 `settings.json` 的 `modules.disabled`（寫不進時只停用該次）、記 log，並提示已停用（`.moduleDisabled`），可前往「模組」頁面。
- **執行中**：有 `Installed Modules/` 時，`FlowPlayer` 在背景執行緒訂閱 MetricKit（`CrashReports`，不佔啟動的主執行緒；`metrickitd` 只交給以開發者憑證簽章的 App，ad hoc 簽章的建置如 `scripts/build.sh` 收不到），下次啟動即收到過去的 `MXCrashDiagnostic`，取崩潰執行緒（`threadAttributed`）從頂端往下的前 10 個 frame（`CrashedThread.topFrames`），到 Flow 程式碼所在 image（主執行檔）的第一個 frame（`binaryName`）為止：崩潰在模組呼叫的 Flow 程式碼（如 sink、host callback）時不歸咎模組。其中第一個 binary UUID 只屬於一個已安裝模組者即崩潰的模組，多個模組附同一個 dylib 時略過；比對 `active` 版本的 binary 與 `Contents/Frameworks/` 各 dylib 的 `LC_UUID`（`ModuleBundle.imageUUIDs()`），故升級後不再對應舊版本，`--module` 的模組不比對。不在 `modules.disabled` 時提示（`.moduleCrashed`，排在安全模式的提示之前：MetricKit 每個崩潰只交一次，重新啟動即遺失），使用者同意才寫入 `modules.disabled`（寫不進時只停用該次）。
- **連續崩潰**：有 `Installed Modules/` 時，`FlowPlayer` 在啟用模組前（安全模式亦同，中斷連續）寫入 `Installed Modules/.launches/<pid>`（之前連續崩潰的次數），啟動 10 秒後（`InstalledModules.launchWindow`）或 `shutdown()` 時刪除。啟動時行程已結束者的紀錄即崩潰，取其次數的最大值加一後刪除，同時開著的另一個 Flow 的保留。達 2 次、有外部模組、不是安全模式、且這次沒有因載入中崩潰而停用的模組時，提示以安全模式重新啟動（`.repeatedLaunchCrashes`）：同「模組」頁面的重新啟動並加 `--safe-mode`，或繼續。

#### 安裝

`FlowExternal` 的 `ExternalModuleInstaller` 實作安裝；`FlowComposition` 把它包成 `FlowSettingsAPI` 的 `ModuleInstaller`（模組不依賴 `FlowSettingsAPI`，見[分層](packages.md#分層)），App 經 `FlowPlayer.moduleInstaller` 取得（Benchmarks 的 player 沒有）。

- **兩段式**：`prepare(_:progress:)` 在背景解開並檢查 `.flowmodule`（檔案、GitHub URL 或 [Community Modules](#community-modules) 的項目），回傳供確認的 `PreparedModule`；之後 `install(_:)` 或 `cancel(_:)`（刪除解開的檔案）。
- **流程**：
    1. 解到 `Installed Modules/.staging/<pid>-<uuid>.bundle/`（`ModuleArchive.extract`，同 `flow-module verify`：拒絕絕對路徑、`..`、重複與位於 symlink 項目之下的項目），同時逐塊計算檔案的 SHA-256。
    2. 以 `ModuleBundle.validate` 依 `HostSupport.flow` 驗證，`placement` 的 `before`、`after` 須為已加入的模組（否則每次加入都失敗）；不通過時刪除解開的檔案並拋 `.invalidModule`。通過後對各 dylib（未被隔離的）以 `fcntl(F_CHECK_LV)` 詢問 library validation（同 dyld 載入前），系統即在背景評估並保留結果（rename 後亦然），啟用時第一次 `dlopen` 不再於主執行緒等待（25 ms，Resources 有 64 MiB 時 330 ms）；目錄名稱有副檔名，系統才把它當成 bundle，同 `<id>/<version>/` 連 Resources 一起以 XProtect 掃描。
    3. `install` 移除 `com.apple.quarantine`（Gatekeeper 可能在 `dlopen` 時拒絕被隔離、未公證的程式碼），rename 到 `<id>/<version>/`（同版本已在時，原目錄移入 `.staging/`：它可能已載入；rename 失敗時移回），寫入 `receipt.json`（失敗時刪除不是 `active` 的新版本）。
    4. 未加入過的 id 以 `FlowPlayer.add` 加入並依 `modules.disabled` 啟用；已加入的（含 `--module`）以 `retire` 停用並標 `needsRestart`，新版本在下次啟動載入。安全模式不加入也不 `retire`，下次一般啟動才載入，`placement` 也不檢查。
- **`receipt.json`**：`active`（載入的版本）、`source`（`file`、`github:<owner>/<repo>` 或 `catalog`）、`sha256`（`.flowmodule` 檔的）、`added`（第一次安裝的時間，升級時保留）。
- **解除安裝**：`uninstall(_:)` 以 `retire` 停用，receipt 只留 `source`，刪除 `<id>/<version>/`。
- **資料**：停用與解除安裝都不刪除 `Modules/<id>/`（`ModuleContext.storage`），重新安裝沿用；該資料夾有檔案而 receipt 記錄的來源不同（或沒有 receipt）時，`hasOtherSourceData` 為 `true`。
- **清理**：`FlowPlayer` 啟動時刪除 `.staging/` 中行程已結束者的項目（同時開著的另一個 Flow 的保留）與各 id 非 `active` 的版本目錄（如升級前的版本）。
- **`modules.list`**：`PlayerModule` 另有外部模組的 `version`、`source`（`--module` 的為 `development`）與 `placement`，執行中升級的模組顯示載入中的版本。
- **GitHub URL**：`prepare(_:progress:)` 接受 `https://github.com/<owner>/<repo>`、`…/releases/tag/<tag>`、`…/tree/<ref>/<path>`（模組資料夾；`<ref>` 為一段，含 `/` 的分支名被讀成 path 的開頭）與 `…/releases/download/<tag>/<file>.flowmodule`，以 GitHub REST API（`URLSession`）找附件：版本取自檔名 `<id>-<version>.flowmodule`（不知 id 時取第一個使前後分別為合法 id 與 SemVer 的 `-`），不看 tag。repository 取 `releases?per_page=100`（最近 100 個 release，略過 draft 與 prerelease）中唯一 id 的最新版本；tag 取該 release 唯一的 `.flowmodule` 附件，或唯一 id 的最新版本；資料夾以 contents API 讀 `<path>/flowmodule.json` 的 id，再取該 id 的最新版本。多於一個 id 時拋 `.multipleModules`。下載到暫存檔後同檔案的流程，Task 取消即中止下載；下載中至多每 100 ms 及下載完成時以 `ModuleDownloadProgress`（已下載與總大小，未知時為 `nil`）回報進度，確認視窗據此顯示進度。來源為 `github:<owner>/<repo>`（小寫：GitHub 不分大小寫）。
- **入口**：只經前端：設定視窗「模組」頁面（清單中的 Community Modules、「加入」選單的開檔與 GitHub URL、拖放）與開啟 `.flowmodule`（Finder、拖到 Dock 圖示、`open`、`flow-module install`）；不是 Command 或 Property，MCP、`flow` 與 `flow://` 無法安裝（網頁可開啟 `flow://`），交給它們的 `.flowmodule` 只顯示錯誤。App 匯出 UTType `dev.lanstar.flow.module`（conform `public.data`、`public.archive`，不 conform zip，以免被封存工具開啟）並為其 Owner；`AppModel.open` 把 `.flowmodule` 交給 `ModuleInstallModel.prepare(_:)`、開啟設定視窗，不當成影片播放。
- **確認**：`FlowUI` 的 `ModuleInstallModel`（App 持有，設定視窗尚未開啟時也能接收）準備時切到「模組」頁面並顯示 sheet：準備中可取消（取消 Task，中止下載）；之後列出變化（安裝、更新、降級、重新安裝）、版本、來源、id、`requires`、`provides` 與不為 `.last` 的 `placement`，說明模組未經簽章、Flow 無法保證其行為，並以 Flow 的權限（含 TCC）執行，已安裝的版本來自其他來源（`replacesOtherSource`）與 `hasOtherSourceData` 時另外提醒。GitHub URL 首次安裝即信任該來源。錯誤以 alert 顯示 `ModuleInstallError.message`，使用者取消的不顯示。
- **「模組」頁面**（見[設定視窗](../settings.md#設定視窗)）：在 Finder 中顯示的資料夾取自 `ModuleInstaller.dataFolder(of:)`。偏好順序只來自 manifest，沒有 `modules.order`。
- **檢查更新**：`checkForUpdates()` 依各已安裝模組 receipt 的 `github:` 來源列出 release，每個 repository 只請求一次；各模組取 `<id>-<version>.flowmodule` 的最新版本，比已安裝版本新者回傳 `ModuleUpdate`（id、版本、新版本與 `source`：附件 URL 或清單的 `CatalogModule`）；安裝仍以 `source` 經 `prepare(_:progress:)`、確認、`install`。repository 不存在（404）或沒有該 id 附件的略過並記 log，其他錯誤中止檢查。從清單安裝的見 [Community Modules](#community-modules)。

#### Community Modules

經 PR 審查的社群模組清單 `community/modules.json`，每筆以 SHA-256 釘住一個版本的 `.flowmodule`；欄位與提交方式見[模組開發](../module-sdk.md#community-modules)。

- **發布**：官網建置時檢查 schema，發布為 `https://flow.lanstar.dev/modules.json` 與列表頁 `/modules`。
- **檢查**：CI 的 `catalog` job 執行 [`flow-module catalog lint`](#sdk)，它與 App 都以 `FlowModuleFormat` 的 `ModuleCatalog` 讀取；App 忽略不認得的 key，讀不懂的項目略過並記 log。
- **讀取**：`CommunityCatalog`（`FlowExternal`）以 ETag 重新驗證快取 `~/Library/Caches/dev.lanstar.flow/community-modules`（第一行為 ETag，其後為 JSON；同在一個檔案，兩者必相符）。請求失敗或回應讀不懂時用快取，沒有時拋錯；讀不懂的快取視為沒有，不重新驗證。只列出 `abi` 為 Flow 支援者。
- **安裝**：`prepare(_:progress:)` 收 `CatalogModule`，下載的檔案符合清單的 SHA-256 才解開（否則 `.checksumMismatch`），manifest 的 id 與版本也須與清單相同；其餘同[安裝](#安裝)。
- **更新**：receipt 的 `source` 為 `catalog` 的模組只依清單更新，其他來源的即使在清單上也不依清單。
- **「模組」頁面**：與 `modules.list` 依 id 合併成一個清單（`FlowUI` 的 `ModuleListEntry`），清單的版本未安裝時顯示安裝按鈕。每次出現時重新讀取清單，其間保留已顯示的；重新讀取失敗時亦同。

#### 官方模組

Flow 維護、但不隨 App 出貨的模組，放在 [`xlanstar/flow-modules`](https://github.com/xlanstar/flow-modules)，同第三方模組以 SDK 開發，經 [Community Modules](#community-modules) 安裝（ADR 31）。

- **放哪裡**：沒有它 Flow 就不完整，或需要 SDK 沒有的能力者放 `Modules/`；特定風格或選配的效果（如 Anime4K、ArtCNN）放 `flow-modules`。SDK 缺的能力若第三方也用得到，先補 SDK，不為此內建。
- **結構**：每個模組一個資料夾，各有自己的 package、`flowmodule.json` 與版本；GLSL 轉 Metal 的腳本、與 mpv 比對的測試工具與 CI 共用。
- **id**：`dev.lanstar.<名稱>`；`dev.lanstar.flow.` 保留給內建模組。
- **發布**：每個模組各自發 release（tag 為 `<名稱>-v<version>`），再更新 `community/modules.json` 並部署官網。GitHub 網址的「檢查更新」只看最近 100 個 release，故以清單為主要的安裝方式。
- **相容**：CI 以已發行的 SDK 與 Flow 的 `main` 各建置一次並執行 `flow-module test`，每週亦同，在 Flow 發行前發現 SDK 或 ABI 0 的變更弄壞模組。

#### SDK

`Packages/ModuleSDK` 不依賴 Flow 的其他 package，`Package.swift` 不用 `unsafeFlags`；作者以 SwiftPM 引用，SDK 靜態連結進自己的 binary。作者的使用說明見 [`module-sdk.md`](../module-sdk.md)。

- **`FlowModuleSDK`**：依 `flow_module.h` 設計的 Swift 協定，命名與概念對應 `FlowModuleAPI`（`FlowModule`、`ComponentRegistry`、`MediaSourceFactory`、`DemuxerFactory`、`VideoDecoderFactory`、`AudioDecoderFactory`、`SubtitleDecoderFactory` 與其建立的物件，`RenderNode`、`ShaderNode`、`Metal4ShaderNode`、`Metal4SamplerNode`、`FilterNode`、`Metal4FilterNode`，`NodeType`（`graph`）、`NodeParameter`，`PropertyDescriptor`），值型別（`VideoFormat`、`Track`、`Packet`、`VideoFrame`、`NodeDescriptor`、`NodeContext` 等）自行定義，不隨 `FlowModuleAPI` 重構。涵蓋 `flow_module.h` 的全部 capability；`FlowModule.uses` 預設為 `Capability.all`。SDK 的 `ModuleHost`（與 Kernel 的 `ModuleHost` 無關）為 `FlowHost`（`moduleID`、`componentID(_:)`、capability、log、`makeReference` 建立的 `HostReference`、`storageDirectory()`、`resourcesDirectory()`、載入其中 metallib 的 `makeShaderLibrary(device:named:)`），`ModuleError` 帶 `FLOW_ERROR_*` 與訊息（描述為 `message (incompatible)`，同 Flow 的 `NativeModuleError`），模組拋出的其他 error 以 `FLOW_ERROR_FAILED` 與其描述交給 Flow。
- **入口**：模組以 `@_cdecl("flow_module_v0")` 匯出入口，呼叫 `FlowModuleSDK.entry(_:host:module:error:)`，不用 macro（作者不必建置 swift-syntax）；入口在主執行緒以 `init(host:)` 建立模組，`FlowModule.destroy` 釋放它，模組的 `deinit` 隨之執行。
- **橋接**：元件以 factory 的 associated type 指定建立的物件，SDK 以泛型子類別包成 vtable，資料平面不經 existential；節點的 `FlowMetal4Node` 與 sampler 的 `FlowMetal4Sampler` 為各節點共用的常數（sampler 的 bridge 保留 `prepare` 交出的每個函式到 `destroy`），`encode` 把 `FlowMetal4NodePass` 讀成 `Metal4NodePass`（`bindings`、`scratch` 直接讀 C 的指標陣列，只有 `count` 與越界即 `precondition` 失敗的 subscript，不遵循 `Collection` 以免泛型成員配置；`storeFrameInfo(at:)`、`storeUniform(_:at:)` 同樣檢查範圍與對齊），不配置；`Metal4ComputeKernel` 在 `prepare` 以 `AtomicLazyReference` 保存第一個 device 的 pipeline state 與 argument table（另一個 device 失敗），`dispatch` 讀取後綁定並依 `threadExecutionWidth` dispatch，`descriptor` 與 `NodeContext` 的 JSON 以 `JSONSerialization` 對應，`set_quality` 只在多個品質層級時提供；`Packet.owner` 為 Flow 計數的 `HostReference`，decoder 要在 `decode` 之後使用 bytes 時自行 `retain`。
- **Swift 類別**：SDK 不用 `@objc` 與 `NSCoding`，Swift 型別不跨 image。Swift 類別仍以模組名稱登記於 ObjC runtime（如 `_TtC13FlowModuleSDK19Metal4ComputeKernel`），每個 Swift 模組都靜態連結一份 SDK：名稱相同時，每多載入一個，runtime 就對 SDK 的 16 個類別警告「implemented in both」，`NSClassFromString`、`_typeByName` 只找到先載入者（SDK 版本不同時 layout 也不同），啟用也較慢。故 Swift 範本以 SwiftPM 的 `moduleAliases`（SE-0339）把 `FlowModuleSDK` 改名為 `FlowModuleSDK_<id>`（`ModuleTemplate.sdkAlias`：id 的 `.` 改為 `_`、`-` 改為 `__`；`a.-b` 與 `a-.b` 同名，不處理）。SwiftPM 改名整個 graph 中的該模組，原始碼的 `import FlowModuleSDK`、`FlowModuleSDKTesting` 與 `FlowMetalLibrary` 不變；已在 Swift 6.4.2 的 SwiftPM（預設與 native build system）驗證。已建置而未改名的模組照常載入，彼此仍重複；兩個模組的 target 同名時，它們自己的類別也同名。
- **`FlowMetalLibrary`**：build tool plugin，以 `xcrun metal -std=metal4.0` 把 target 的 `Shaders/*.metal` 編成該 target 的 resource `<target>.metallib`（include path 含 target 的 `Shaders/Include`，及其 package 與依賴 package 的 `Shaders/Include`，即 SDK 的 Shader ABI 標頭；target 須 `exclude` `Shaders`，以免 SwiftPM 也編譯 `.metal`）；經 `sh` 先以 `xcrun -f metal` 確認 Metal Toolchain，缺少時印出 `xcodebuild -downloadComponent MetalToolchain`；`MetalLibraryPlugin` 的精簡版，不附標頭的文字，也不加 `-Werror`（新版編譯器的警告不應使已發布的模組無法建置）。建置與測試共用同一份：`build` 從 resource bundle 複製，測試從模組 target 的 `Bundle.module` 取得。
- **`FlowModuleSDKTesting`**：假 host `TestHost`，呼叫模組的入口（Swift 模組以型別直接呼叫 `FlowModuleSDK.entry`，其他以 `entry` 或 `dlsym` 找測試行程的 `flow_module_v0`；`moduleID` 預設取自 `#filePath` 以上第一個 `flowmodule.json`）、啟用與停用，並依 Flow 的規則與措辭（主執行緒、只在啟用期間、雙方皆列的 capability、id 以 `moduleID` 加 `.` 開頭、vtable 的 `size`）經 C ABI 驅動模組註冊的元件，以名稱（不含前綴）查元件、節點類型與 Property（同 Flow 讀取 JSON 並檢查參數；`TestNodeType.make` 在另一個執行緒以正規化的參數執行），`open(_:)` 依 scheme 選 media source，記錄 log、幀、PCM 與字幕事件，以 `liveReferences`、`isDestroyed` 檢查釋放；作者不需 Flow 即可測試。節點同 Flow 讀取 descriptor、以 JSON 傳 context 並在主執行緒 `destroy`；Frame Graph 的類型以 `TestNodeType.makeFilterNodes` 取得 `TestFilterNode`，其 `prepare` 同段先把輸出填成輸入並拒絕改變幀率，`run` 以 IOSurface-backed 的 `CVPixelBuffer` 在預設裝置上跑一幀並回傳新的輸出 buffer；`TestDisplayNode.run` 在預設裝置上以自己的 `MTL4CommandQueue` 跑一次 pass（256 bytes 的 uniforms），等 GPU 完成後回傳 shared 的輸出紋理，輸出紋理與 uniforms 可由測試指定；sampler 則把 `prepare` 交出的函式連入每個輸出像素呼叫一次 `flow_sample` 的測試 kernel（同 `flow_display` 在 1:1 的 hook），`encode` 寫 uniforms 後 dispatch；`render` 以 `TestImage`（luma 平面為 `r16Float`、chroma 為 `rg16Float`、其餘 `rgba16Float` 的輸入，或 `TestImage.storage` 指定的格式與解碼平面的整數及其 multiplier；`render` 的結果帶輸出的格式）`configure` 後 `run` 並讀回，輸出先填 NaN，執行後仍有 NaN 即失敗；`gpuTimes` 把 `render` 的一幀跑多次（`TestFilterNode` 亦有），每幀重用紋理與 command buffer、輸出為 private，以 commit feedback 的起訖時間回傳每幀的 GPU 時間；`encodeAllocations` 同樣組 pass，在同一個 encoder 先 `encode` 一次暖身，再以 `malloc_logger`（非公開 API，C target `FlowModuleSDKAllocationCounter`，同 `DataPlaneAllocationTests`）計數第二次 `encode` 在呼叫執行緒的配置，不 commit。
- **Rust SDK**（`SDK/rust`，Cargo workspace）：`flow-module-sdk-sys` 為 bindgen 由 header 副本產生並提交的原始綁定（測試重新產生並比對，`FLOW_UPDATE_BINDINGS=1` 時改寫；整數常數取所填欄位的型別），另以測試比對 layout 快照；作者建置時不需 bindgen 與 libclang。`flow-module-sdk` 為 bridge 與慣用 API，trait 與型別對應 `FlowModuleSDK`（factory 以 associated type `Product` 指定建立的物件，`ComponentRegistry` 為 `register_media_source` 等），命名依 Rust 慣例（`PcmFormat`、`AssEvent`），`flow_module!` 匯出 `flow_module_v0`；涵蓋 5 種媒體元件、`metal4` 節點、sampler（`register_sampler_node`）、節點類型（`register_node_type`，`NodeType::graph`，`make` 回傳 `EntryNode`：`Metal4ShaderNode`、`Metal4SamplerNode` 或 Frame Graph 的 `Metal4FilterNode`）與 Property（`register_property`、`PropertyKind`）。crate 名稱與 Swift package 相同、不與命令列工具 `flow-module` 同名。`FlowModule::USES` 預設為 `Capability::ALL`，`ModuleHost` 另有 `component_id`、`make_shader_library`（同 Swift 的規則與訊息），`ModuleError` 顯示為 `message (incompatible)`，`ErrorCode` 的 `Debug` 為常數名。
    - **依賴**：`flow-module-sdk-sys`；節點以 `objc2-metal` 0.3.2（首個含 `MTL4*` 者）以上的型別傳 Metal 物件（`&ProtocolObject<dyn MTLDevice>` 等），開啟 compute 節點所需的 feature，連同 `objc2`、`objc2-foundation`（`NSString`、`NSURL`、`NSError`）re-export，作者不必自行依賴；descriptor 與 context 的 JSON 以 `serde_json` 對應。
    - **Panic**：每個 `extern "C"` callback 以 `catch_unwind` 攔截，有回傳碼者以 `FLOW_ERROR_FAILED` 與 panic 訊息失敗，其餘回傳預設值。
    - **執行緒**：trait bound 依 header 的規則：factory、media source 與節點為 `Send + Sync`（節點的方法皆取 `&self`，`configure` 可與 `encode` 並行），factory 建立的物件為 `Send` 且方法取 `&mut self`（同一時間一個呼叫）；demuxer 的 `cancel` 改為 make 後取一次的 `canceller`，bridge 只借用各 callback 用到的欄位，故可與其他方法並行。`ComponentRegistry` 不是 `Send`。
    - **所有權**：`PixelBuffer` 依 CF 規則計數，`HostReference` 複製即 retain、drop 即 release；demuxer 以 `ModuleHost::share_bytes` 交出 packet 的 bytes，其 owner 的計數隨 packet 交給 Flow，decoder 以 `Packet::retain_bytes` 在呼叫後延用。
    - **有效期間**：Flow 傳給 demuxer 的 `HostMediaSource`、`MediaOpener` 及傳給 video decoder 的 `FrameSink` 與 bridge 共用一個存活旗標（`Arc<RwLock<bool>>`）：bridge 的 `destroy` 先 drop 元件，再以寫鎖標記失效（`make` 失敗時亦同），之後 `read`、`open` 回 `FLOW_ERROR_REVOKED`，`push` 等不做事；每次呼叫持讀鎖，不配置，故 `destroy` 等待進行中的呼叫。`MediaOpener` 開啟的 source 由呼叫者 `destroy`，有效到 drop 為止，不共用旗標。`PcmSink` 由 bridge 保存、只借給 `decode` 與 `drain`。`make_reference`、`share_bytes` 以 thread-local 計數確認本執行緒正在 Flow 的呼叫中（每個 callback 加減一次，`FlowModule.destroy` 除外），否則 panic；模組自己的執行緒改用 `unsafe` 的 `*_unchecked`，由作者保證 Flow 仍持有模組的物件。
    - **節點**：`ShaderNode`／`Metal4ShaderNode`／`Metal4SamplerNode` 對應 Swift 的協定，以 `ComponentRegistry::register_display_node`／`register_sampler_node` 註冊（sampler 的 `encode` 收只含 uniforms、headroom 與狀態的 `Metal4SamplerPass`；`make` 交出的節點不論種類，其 bridge 開頭為同一個 `*const dyn ShaderNode`，故 `update` 收 `&[&dyn ShaderNode]`）；`encode` 把 `FlowMetal4NodePass` 讀成借用其指標的 `Metal4NodePass`（uniforms 只經 `store_frame_info`、`store_uniform` 檢查範圍與對齊後寫入：`store_uniform` 可能留下未初始化的 padding，故讀回的 `uniforms()` 為 `unsafe fn`；`scratch` 為紋理的 slice，`bindings` 依索引讀 C 的指標陣列），不配置，缺紋理時略過該次呼叫；`residency_set` 借用節點自己保存的 residency set。`Metal4ComputeKernel` 同 Swift 的語意，以 `OnceLock` 保存第一個 device 的 pipeline state 與 argument table（SDK 以 `unsafe impl Send/Sync` 負責：建立後唯讀，table 只在 Render 執行緒使用），`dispatch` 借給 `bind` 的 `Metal4KernelTable` 檢查索引小於宣告的數量後呼叫 objc2 的 unchecked 綁定。`Metal4NodeObject<P>` 同樣以 `OnceLock` 保存節點自己的 Metal 物件，`P` 限 sealed trait `ThreadSafeMetal` 列的 `MTLBuffer`、`MTLLibrary`、`MTLResidencySet`、`MTLTexture`（Metal 允許任何執行緒使用），所以 SDK 的 `unsafe impl Send/Sync` 成立。
    - **測試**：feature `testing` 的 `testing::TestHost`（不另開 crate）直接以型別呼叫 `entry::<M>`，不經符號；moduleID 預設取 `CARGO_MANIFEST_DIR/flowmodule.json` 的 `id`（`builder()` 可指定）。registry 的檢查與措辭同 Flow 與 Swift 的 `TestHost`（以建立 `TestHost` 的執行緒代替主執行緒），元件以 `Arc` 包裝依名稱取得，各物件持有模組的 lifetime，`retire` 後全部釋放才呼叫 `FlowModule.destroy`；media source 以 SDK 的 `HostMediaSource` 經 ABI 讀取，demuxer 的 opener 經 `TestHost::open` 開啟，decoder 記錄幀、PCM 與字幕事件，節點只做 `configure`、`prepare`、`set_quality`（不跑 GPU），sampler 另有寫 uniforms 的 `encode_uniforms`，Frame Graph 的類型以 `make_filter_nodes` 取得只做 `prepare` 的 `TestFilterNode`。SDK 自己的測試以 dev-dependency 自身開啟 `testing`，`tests/bridges.rs`、`tests/nodes.rs` 建在其上，需要 ABI 邊界值（較短的 struct、缺紋理的 pass）者為 crate 內的單元測試。
    - **範例**：`SDK/rust/example` 為 SPEC 的 Rust 範例，同 `AllocationCounter.c` 以 `malloc_logger` 匯出配置計數。
- **Shader ABI 標頭**：`Packages/ModuleSDK/Shaders/Include/Flow/` 為 `FlowMetal` 的 `Shaders/Include/Flow/` 的副本，供模組編譯 shader（見 [Metal](#metal)）；`FLOW_SHADER_ABI_MAJOR` 與 SDK 的 `VERSION` 無關，只表示原始碼的相容，執行期只靠 `FlowFrameInfo` 只追加欄位的規則。
- **`flow-module`**（`Packages/ModuleTools` 的 `FlowModuleCLI`）：作者的命令列工具，`--help` 列出各指令，`help <指令>` 與 `<指令> --help` 印出該指令的選項；引數錯誤只印訊息、該指令的一行用法與 `help` 的提示。結束碼 `0` 成功、`64` 引數錯誤、`1` 其他失敗。
    - `init`：以 `--lang` 的範本建立專案與 `flowmodule.json`：`swift`（預設；SwiftPM，`FlowModuleSDK`，附 `FlowModuleSDKTesting` 的測試）、`c`（SwiftPM，`FlowModuleABI` 的 `flow_module.h`）、`rust`（Cargo 的 `cdylib` 與 `rlib`，依賴 Rust SDK 的 `flow-module-sdk`，`tests/` 以 feature `testing` 的 `TestHost` 測試，release 以 `strip = "debuginfo"` 建置）、`cpp`（CMake，以 FetchContent 取得 `flow-module-sdk` 該版本，連結其 `CMakeLists.txt` 的 INTERFACE target `FlowModule::ABI`）；`--c` 為 `--lang c` 的別名，印出棄用警告。範本在 `SDK/swift-template/` 與 `SDK/<lang>/template/`，名為 `MyModule`（Rust 為 `my_module`，Swift 與 Rust 的模組型別為 `MyModuleModule`，C++ 測試的模組 id 為 `com.example.mymodule`），`init` 以資料夾名稱（型別名已以 `Module` 結尾時不再加）與 `--id` 取代（含 Swift 範本的 SDK alias，見 Swift 類別），`name` 預設為資料夾名稱的各字首大寫，寫 manifest 後依語言印出下一步（`cd` 用作者給的路徑）。SwiftPM 範本（Swift、C）的 target 預接 `FlowMetalLibrary` 與 `exclude: ["Shaders"]`（附 `Shaders/.gitkeep`），C 範本以 `TestHost()`（`dlsym`）測試；C 與 C++ 範本列出 `FlowModule.uses`；C++ 範本的測試為完整的 `FlowHost` 與記錄註冊 id 的 registry（拒絕模組 id 以外的 id），ctest 逾時 30 秒，`CMakeLists.txt` 的註解列出 Objective-C++ 節點要加的設定。`--sdk <checkout>` 改用 checkout 的 SDK：Swift 與 C 改為 `.package(path:)`（本機 package 以資料夾命名，`package:` 改為 `ModuleSDK`），Rust 加 `[patch.crates-io]`，CMake 在 `FetchContent_MakeAvailable` 前設 `FETCHCONTENT_SOURCE_DIR_FLOW_MODULE_SDK`。
    - `build`：依根目錄的 `Package.swift`、`Cargo.toml`、`CMakeLists.txt`（先找到者）建置唯一的 dynamic library（或 `--product`），與根目錄的 `flowmodule.json` 打包為 `.build/flow-module/<id>-<version>.flowmodule`（並刪除該處同 id 其他版本的；`--output` 另指時不刪），bundle 留在 `.build/flow-module/<id>/`；建置前先檢查 manifest 與 `HostSupport.flow` 的 `abi`、`requires`。SwiftPM 以 `swift build -c release --arch arm64` 建置 product（dylib 有 `_TtC13FlowModuleSDK` 開頭的類別名稱時警告，並印出要補的 `moduleAliases`），其各 target 的 resource bundle（`<package>_<target>.bundle`，扁平或含 `Contents/Resources/`）中的 `.metallib` 複製到 `Contents/Resources/`；Cargo 以 `cargo build --lib --release --target aarch64-apple-darwin` 建置 `cargo metadata` 中的 `cdylib`（其 package 的 `version` 須與 manifest 的相同）；CMake 在 `.build/cmake/` 以 Release、arm64 設定並建置，`CMAKE_LIBRARY_OUTPUT_DIRECTORY_RELEASE` 指向 `.build/cmake/flow-module/` 以找到 dylib。Cargo 與 CMake 專案根目錄的 `Shaders/*.metal` 以 `xcrun metal -std=metal4.0` 編成 `.build/flow-module/<library>.metallib`（include path 為 `Shaders/Include` 與 Shader ABI 標頭，同 `FlowMetalLibrary`；先以 `xcrun -f metal` 確認 Metal Toolchain，缺少時同 `FlowMetalLibrary` 印出安裝的指令）。專案根目錄的 `LICENSE`、`LICENSE.txt`、`LICENSE.md`（`LicenseFile`；symlink 取其內容）也複製到 `Contents/Resources/`。metallib 或 LICENSE 與 `--resources` 的檔案同名時失敗。複製到 bundle 的 dylib 在簽章前以 `strip -x` 去掉 local symbol：匯出的符號、ObjC 與 Swift metadata 不受影響（Anime4K 由 1.30 降為 0.71 MB）；之前先以 `dsymutil` 寫出 `.build/flow-module/<id>-<version>.dSYM`，UUID 相同，沒有除錯資訊時仍有函式名稱，其他版本的不刪。外部工具失敗時說明在做什麼（如 `compiling Shaders/*.metal failed; see the errors above`）。
    - `pack`：不用 SwiftPM 者以 `--binary`、`--manifest` 打包；不 strip，因為可能是 debug 建置。`build` 與 `pack` 另可加 `--resources`、`--framework` 與 `--output`（不取代資料夾）；打包時以 `codesign -s -` 重簽各 dylib，並同 `verify` 檢查結果，不通過即失敗。`.flowmodule` 為 `ditto -c -k` 壓縮的 bundle（zip 的根即 `Contents/`），不含 resource fork 與延伸屬性。
    - `verify`：`.flowmodule` 須每個 byte 皆屬於中央目錄列出的項目（無註解），並拒絕絕對路徑、`..`、重複與位於 symlink 項目之下的項目（名稱同 APFS 不分大小寫與 Unicode 正規化比較），再以 `ditto -x -k` 解到暫存資料夾（`FlowModuleFormat` 的 `ModuleArchive`，與[安裝](#安裝)共用）；以 `ModuleBundle.validate` 依 `HostSupport.flow`（同版本 Flow 的 ABI 與 capability，`FlowExternalTests` 確認與 loader 一致）檢查 manifest、symlink、Mach-O、入口、依賴、簽章，以及 `Contents/Resources/` 的 `.metallib` 為一般檔案且開頭為 `MTLB`（不載入）。缺少 capability 時列出此工具支援的並提示工具可能比模組的 SDK 舊，與支援的某個編輯距離在 2 以內者另附上它（`media.sources (did you mean media.source?)`），新舊 capability 的名稱可能相近，故不斷定為拼錯；manifest 的錯誤只列一次檔名並說明格式（SemVer、反向 DNS）。`Contents/Resources/` 沒有 LICENSE 時只警告：是否須附聲明依授權而定，Flow 也不檢查。也接受解開的 bundle。不給檔案時（`verify`、`test`、`install` 皆同），取目前資料夾或 `--package-path` 的 `flowmodule.json` 推得 `build` 的輸出，不存在即提示先 `build`。
    - `--version`：印出 `HostSupport.flow` 的 ABI、`init` 所用的 Swift 與 Rust SDK 版本（`ModuleTemplate.swiftSDKVersion`、`rustSDKVersion`）與 capability，供作者判斷工具是否太舊；不含 Flow 的版本。
    - `run`：以 `open -n -W` 啟動新的 Flow 並傳 `--module`（見[啟動參數](../cli.md#flowapp-的啟動參數)），等到 Flow 結束；未指定模組時先 `build`，`.flowmodule` 解到暫存資料夾。`--app` 指定 Flow.app。
    - `install`：以 `open` 把 `.flowmodule` 交給 Flow（`--app` 指定 Flow.app），同 Finder 開啟，經確認才安裝。
    - `test`：以 `flow-module-conformance`（`--runner`，否則取 `flow-module` 同目錄者，再自行搜尋 PATH，不經 `env`）跑 conformance（見下）的通用情境，`--spec` 改跑 SPEC 情境，輸出原樣顯示，失敗時結束碼為 `1`；runner 依賴 `FlowExternal`，故不在 `ModuleTools`，與 `flow-module` 一起發行。
    - **內嵌**：`ModuleTools` 的 build tool plugin `EmbedSDKFiles`（product，依 target 選資料夾）以 executable `EmbedFiles` 把範本與 Shader ABI 標頭（正本 `Modules/Metal/Shaders/Include`）產生為 `flow-module` 的 `SDKFiles` 字串，把 `SDK/conformance/scenarios` 產生為 runner 的，兩者皆為單一執行檔；略過 `.DS_Store`、`Cargo.lock` 與範本的 `.gitignore` 列出的根目錄項目（在原處建置留下的）。
    - `checksum`：印出 SHA-256。
    - `catalog lint [<清單>]`：檢查 [Community Modules](#community-modules) 的清單（預設 `community/modules.json`），並以 `curl`（只用 https）下載每個模組，比對 SHA-256、同 `verify` 檢查（沒有 LICENSE 也算問題：清單的項目皆列出 `license`，由 Flow 介紹給使用者下載，補上只需一個檔案）、比對 manifest 與清單；最後一次列出所有問題。`--offline` 只檢查清單。
- **版本與同步**：`Packages/ModuleSDK/VERSION`（及各 `SDK/<lang>/VERSION`）為 SemVer，major 等於 `FLOW_MODULE_ABI_MAJOR`，`SDK/` 的範本中引用 `flow-module-sdk`（Swift 為 repo 的 URL，Rust 為 crate）的行與 `SDK/rust/Cargo.toml` 的版本須為該版本（prek 以 `scripts/check-sdk-version.sh` 檢查），minor 隨新增的 capability 或 product，patch 為修正。`main` 上 `Packages/ModuleSDK` 變更時，`module-sdk.yml` 以 `git subtree split` 推到 [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk)，`VERSION` 尚無 tag 時打該 tag（不加 `v`，已發布的 tag 不移動）；作者以 SwiftPM 引用該 repo，該 repo 不收 PR。`main` 上 `SDK/rust` 變更時，`rust-sdk.yml` 把 crates.io 尚無的 `SDK/rust/VERSION` 依序發布為 `flow-module-sdk-sys`、`flow-module-sdk`（未設定 `CARGO_REGISTRY_TOKEN` 時略過）；PR 以 `cargo publish --dry-run` 檢查。`Packages/ModuleSDK` 附與 repo 相同的 `LICENSE`（Apache-2.0）與 `NOTICE`。
- **副本**：Swift 與 Rust SDK 發布的檔案中，`flow_module.h`、layout 快照、`LICENSE`、`NOTICE` 與 Shader ABI 標頭只改正本（Shader ABI 的正本為 `FlowMetal` 的，內建 shader 也用）；`SDK/copies.txt` 每行為 `<正本> -> <副本>`（檔案或資料夾），`scripts/sync-sdk-copies.sh` 依此複製，prek 以 `scripts/check-sdk-version.sh` 比對。
- **Layout 快照**：`SDK/abi/layout.json` 以 typedef 名稱記錄 `flow_module.h` 各結構與 Shader ABI 的 `FlowFrameInfo` 的 tag、size、alignment 與欄位 offset，由 `SDK/abi/tools/dump-layout` 以 clang 產生（C 與 Objective-C 須相同）。prek 以 `scripts/check-abi-layout.sh` 檢查快照與 header 一致、tag 的格式，並與 `HEAD`（CI 為其 parent）的快照比較：`FlowStr`、`FlowTime` 不變，其餘只在同一 ABI major 內於結尾追加欄位（位於原 size 之後），`FlowFrameInfo` 跨 major 亦然；不分 major，size 不變時 tag 不變，size 改變時修訂號須變大（hook 與 CI 的比較基準不同，可跳號），新增的 struct 從 `_r1` 起。`--test` 以改動過的快照測試這些規則（prek 在腳本變更時執行）。`FlowModuleABITests` 以 `MemoryLayout`、`Mirror` 與型別名稱比對副本的 size、欄位與 tag（`FlowFrameInfo` 除外）。
- **Struct tag**：Swift 以 C struct 的 tag 命名匯入的型別（mangling 為 `So…`，不含模組名），runtime 以此名稱在整個行程共用 type metadata，Flow 自己的也算在內；header 不同的 image 共用時，未特化的泛型程式碼（`Array`、`MemoryLayout<T>`、值的複製）用先建立者的 size 而越界讀寫，module alias 無效。故帶 `size` 的 struct 寫成 `typedef struct FlowHost_r1 { … } FlowHost;`：tag 帶 layout 修訂號，size 改變時加一，typedef 名稱不變；`FlowStr`、`FlowTime`（不變）與 `FlowFrameInfo`（SDK 不匯入）沒有修訂號。size 相同時共用無害：imported struct 的 value witness 只有 size、stride 與 alignment。C 的 tag 不進 binary 介面，已建置的模組照常載入（以舊 header 建置者的 tag 沒有修訂號，與新者分開、彼此仍共用）；C／C++ 須以 typedef 名稱引用 struct。Swift 的訊息以 `ABIStruct.typedefName` 顯示 typedef 名稱。`SDKModuleTests` 在 Flow 的行程中載入以 Flow 的 header 與以 `FlowHost` 加大、修訂號加一的 header 建置的 Swift 模組，確認各 image 的泛型 size 與複製。
- **Conformance**：`Modules/External` 的 executable `FlowModuleConformance`（`flow-module-conformance`）以 Flow 的載入器（`NativeModule`）對模組（`.flowmodule` 或 bundle，先依 `HostSupport.flow` 驗證）跑情境，預設為內嵌的 `SDK/conformance/scenarios/`（`--scenarios` 另指資料夾），不依賴 checkout。每個情境在子行程中執行（以內部選項 `--child <檔案>` 呼叫自己，子行程把結果寫成 JSON，模組副本與 storage 放在該檔所在、由父行程刪除的資料夾，子行程被終止也不殘留），模組 crash 只使該情境失敗（`crashed: signal …`；子行程攔截 Mach exception 與 `SIGABRT` 後立即以 128 加 signal 結束，不等系統的 crash report），逾 60 秒即終止並失敗，也消除多份模組載入同一行程時 ObjC runtime 的類別重複警告；各情境的子行程同時執行（至多 CPU 核心數；含 `render` 或 `encode` 步驟者一次一個，因行程第一次使用 GPU 時 Metal 驅動即佔約 170 MB），結果依情境順序輸出；含 `encode` 步驟的情境跑兩次子行程，先開 Metal 的 API 與 shader validation，通過後關閉再量配置。`activate` 步驟（不預期錯誤者）拋錯時，之後含這種步驟的情境標為 `skip: activate failed`。測試以 `outcomes(of:on:isolation:)` 在行程內或子行程中執行。情境分兩類：通用（任何模組皆應通過：`activate`、`destroy`、`encode`、`nodes`、`requires`）為預設，標 `"spec": true` 者檢查 `SDK/conformance/SPEC.md` 的標準範例，以 `--spec` 執行；`--scenario` 只跑指定者，不論類別。每個情境在 bundle 的暫存副本上執行（入口每個 image 只呼叫一次；子行程中副本的 dylib 為指向原檔的 symlink，系統只在第一次載入新檔時檢查簽章），Flow 的 capability 去掉 `without`，manifest 的 `id`、`requires` 可替換；步驟為 `activate`、`deactivate`、`registerAgain`、`registerNodeAgain`、`play`（經模組的來源、demuxer 與 decoder 播放 URL）、`render`（經 `FlowExternal` 的 adapter 在 GPU 上跑節點，沒有 Metal 4 GPU 時略過）、`retire`（停用並 `retire`，放開 Flow 持有的一切後等 `FlowModule.destroy`：模組殘留自己 `ref_make` 的 `FlowRef` 即失敗）、`prepare`（以 64×64 放大到 128×128 的輸入在節點的 hook `configure` 各 Metal 4 節點與 sampler 並 `prepare`，`bindings` 皆與輸入同規格，`arguments` 為 `make` 收到的參數；`configure` 失敗即節點略過這個 plan，不算錯誤，仍 `prepare` 以檢查 shader，回傳 ABI 以外的值，或因輸出而不論畫面都會被 `NodeScheduler` 略過（缺少畫面的通道，`scale` 不是 `scaledSize`，其後改變尺寸或 offset）才失敗；Display Graph 節點類型以 choice 與布林參數的每種組合 `make`，超過 64 種時每個值各一次，預設值以外的組合可失敗，Anime4K 的 12 種在 Metal 的快取為空時共 0.4 秒；沒有 Metal 4 GPU 時略過）、`encode`（以節點類型的預設參數同樣 `configure`、`prepare` 後，經 adapter 跑一幀沒有 `bindings` 且未略過的節點：commit feedback 沒有錯誤、預填 NaN 的輸出已寫滿，未開 Metal validation 時同一個 encoder 中第二次 `encode` 在呼叫執行緒以 C target `AllocationCounter`（`malloc_logger`）計得 0 次配置；runner 無法提供 Flow 的 `bindings`，有者略過）、`encodeFrameNodes`（各 Frame Graph 節點類型以預設參數 `make` 的節點經 `Metal4FrameSegment` 跑一幀）與 `check`，再比對錯誤、註冊的 id（只比模組 `uses` 的 capability）、`NativeRegistry` 記下的被拒註冊（`refused`：讀得到參數之後被拒者，即 capability、id 前綴、重複與 Flow 端的錯誤；不在主執行緒、NULL 或 info 無效的不記）、與前一次啟用相同的註冊（`registersAsBefore`）與 SPEC 的觀測值（`{id}` 為 manifest 的 id）。模組的 `FlowModule.uses` 缺少情境的 `uses` 時略過該情境，缺少步驟的 `uses` 時略過該步驟。
- **發行**：`flow-module` 與 `flow-module-conformance` 與 Flow 同版本發行：`scripts/build.sh` 建置（arm64、Release），`scripts/sign.sh` 以 Developer ID 簽章（runner 同 Flow.app 載入 ad hoc 簽章的模組，以 `packaging/flow-module-conformance.entitlements` 關閉 library validation）並 notarize 兩者的 `flow-module-<version>.zip`，`release.yml` 上傳到 GitHub Release，tap job 由 `packaging/homebrew/flow-module.rb` 寫入 formula（`depends_on arch: :arm64`；安裝見 [`installation.md`](../installation.md#flow-module)）。
- **測試**：`Modules/External/TestModules` 有純 C（`SyntheticModule.c`，節點在 Objective-C 的 `SyntheticNode.m`）與以 SDK 寫的（`SDKModule.swift`，節點在 `SDKNodes.swift`，測試時以 `swiftc` 建置並靜態連結 SDK）測試模組，與 `FlowModuleSDKTests` 的 `SampleModule` 同為 `SDK/conformance/SPEC.md` 的標準範例模組（6 種元件，節點為 `invert`、`probe`、`sampler`、`broken`；同一輸入的行為只因 capability 而異，ABI 邊界另以規格未定義的輸入測試）。`FlowExternalTests` 的 `ConformanceTests` 以 SPEC 情境跑 C（不含節點）、Objective-C（含 `SyntheticNode.m`）、Swift 與 Rust（PATH 有 `cargo` 時以 `cargo build` 建於 `SDK/rust/target`）的範例，也以通用情境跑它們（`broken` 節點與 `SyntheticNode.m` 刻意被拒的註冊應不通過）與 `flow-module init` 的 C、Swift 範本（Swift 範本以預設的 `uses` 也跑 `nodes`），並確認 `--spec` 的有無決定跑哪一類，並確認殘留 `FlowRef` 的模組（`TEST_LEAK_REF`）不通過 `retire`、manifest id 不符的模組不通過 `activate`、`activate` 拋錯（`TEST_ACTIVATE_FAILS`）後跳過需要啟用的情境；以測試建置的 runner 確認子行程中 crash（`TEST_ACTIVATE_CRASHES`）與逾時（`TEST_ACTIVATE_HANGS`）只使該情境失敗、`nodes` 與 `encode` 接受略過自己的節點（`TEST_INVERT_LEFT_OUT`）、抓出只有某個選項才有的壞節點（`TEST_LABEL_B_BREAKS`），`encode` 抓出不寫輸出（`TEST_INVERT_SKIPS_OUTPUT`）與配置（`TEST_INVERT_ALLOCATES`）的節點（只註冊 `invert` 的 `TEST_INVERT_ONLY`）、`frame-encode` 抓出 `prepare` 失敗的 Frame Graph 節點（`TEST_FRAME_INVERT_FAILS`），以及複製到 checkout 外仍可執行；範例的節點以不配置的方式記錄 `encode`，每個情境為一個 test case，CI 每種語言一個 job（Rust 的另跑 `SDK/rust` 的 `cargo fmt --check`、`clippy`、`cargo test` 與 `cargo publish --dry-run`）；`FlowExternalTests` 另經 `NativeModule` 載入前兩者，驗證協商、註冊與各元件的 adapter（以 bundle 的 `Invert.metallib` 與 `InvertNode` 比對畫面，並檢查 `encode` 不配置），節點與 `encode` 不配置的測試另載入 Rust 範例（PATH 有 `cargo` 時）；header 另以 `-std=c11 -pedantic -Werror` 與 C++ 編譯（`FlowModuleABITests`），SDK 本身以 `FlowModuleSDKTesting` 測試（`FlowModuleSDKTests`，其 `Shaders/` 以 `FlowMetalLibrary` 編譯）。`FlowModuleCLITests` 以 `init --sdk` 用此 checkout 的 SDK 建置、打包並驗證四種範本（Rust 與 C++ 在 PATH 有 `cargo`、`cmake` 時），並跑各範本的測試，Rust 範本另加根目錄的 `Shaders/` 確認 `build` 編出 metallib；另在 Swift 與 C 範本的 `Shaders/` 加 shader（含 `Shaders/Include/` 的標頭），確認 metallib 進入 `.flowmodule` 並可由測試找到（Swift 以 `Bundle.module`，C target 沒有它，取測試 bundle 旁的 resource bundle；不需 GPU）。

## Module API

定義於 `FlowModuleAPI`；模組另可依賴 `FlowMedia`（媒體值型別）與 `FlowDiagnostics`（Logger、signpost、計數器）。

```swift
public protocol FlowModule: AnyObject, SendableMetatype {
    /// 穩定識別碼，如 dev.lanstar.flow.ffmpeg；modules.disabled 保存它
    static var id: String { get }
    /// 顯示名稱，如 FFmpeg
    static var name: String { get }
    init()
    /// 只在這裡註冊；停用時由 FlowModuleHost 撤銷所有註冊
    @MainActor func activate(_ context: ModuleContext) throws
    @MainActor func deactivate()
}

@MainActor
public struct ModuleContext {                   // 皆已標記此模組
    let components: any ComponentRegistry       // 元件
    let vocabulary: any VocabularyRegistry      // Property、Command、預設按鍵綁定（見 player-api.md）
    let player: any PlayerAPI                   // Command／Property／Event（見 player-api.md）
    /// host 可不提供的 registry（含 FlowModuleAPI 看不到的）；沒提供時拋 RegistrationError.unavailable
    func registry<Registry>(_ type: Registry.Type) throws(RegistrationError) -> Registry
}

@MainActor
public protocol ComponentRegistry {             // 每種元件一個 register(_:) overload
    func register(_ factory: any MediaSourceFactory) throws(RegistrationError)
    // DemuxerFactory、VideoDecoderFactory、AudioDecoderFactory、SubtitleDecoderFactory、SubtitleRendererFactory、
    // AudioOutputFactory、PresenterFactory、NodeRuntime（DisplayRuntime 等）、RenderNode（見 rendering.md 的 Runtime 介面）
    func unregister(_ node: any RenderNode) throws(RegistrationError)  // 依識別移除自己註冊的節點
    func unregister(_ type: any NodeType) throws(RegistrationError)    // 依 id 移除自己註冊的節點類型
}

extension ModuleContext {                       // 經 registry(_:) 取得，get throws(RegistrationError)
    var ui: any UIRegistry                      // 設定頁面、設定面板、選單、OSD 的 view（FlowModuleUI，見「Module UI」）
    var storage: any ModuleStorage              // 模組專屬的檔案（見「Storage」）
}
```

```swift
try context.components.register(VTVideoDecoderFactory())
```

- **能力可任意組合**：一個模組可同時註冊多種實作並呼叫 API（如 `FlowMetal` 註冊 runtime 與 presenter）。
- **元件**：`components` 依參數型別分派到該種元件，`NodeRuntime`、`NodeType` 與節點（`descriptor.id`）的 id 重複時拋 `.duplicate`。同時遵循兩種元件協定的型別須以 `as any …` 指定註冊哪一種。節點與節點類型可隨時註冊與 `unregister`（如依使用者清單換掉一組節點），播放中的媒體以新的節點重新編譯（見 [Hook Points](rendering.md#hook-points)）。
- **命名**：`XRegistry` 為模組註冊用的協定（`ComponentRegistry`、`VocabularyRegistry`、`UIRegistry`），`XRegistrar` 為綁定擁有者、可撤銷的實作（`ComponentRegistrar`、`VocabularyRegistrar`、`UIRegistrar`），`XStore` 為所有擁有者的儲存（`ComponentStore`、`ModuleViewStore`），以 `makeRegistrar(owner:)` 建立 registrar、`removeAll(ownedBy:)` 撤銷。
- **Vocabulary**：實作在 `FlowController`，`ModuleHost` 不依賴它，故由 composition root 以 `ModuleHost` 的 `vocabulary`（`VocabularyProvider`）在每次啟用時建立，並以 `ComponentRegistrar.onRevoke` 與模組一起撤銷；`FlowPlayer` 以此提供 `VocabularyRegistrar`。
- **Registry**：`registry(_:)` 用於 host 可不提供的：定義在 `FlowModuleAPI` 依賴以外的 registry（如 UI 框架），由定義它的 target 以 `registry(_:)` 加存取子，`FlowModuleAPI` 不需依賴該 target；以及 `storage`。這些由 composition root 以 `ModuleHost` 的 `registries`（`RegistryProvider`）同樣在每次啟用時建立，registry 並與模組一起撤銷（storage 不需撤銷）。註冊拋 `RegistrationError`，`activate` 照常拋出即可。
- **Storage**：`ModuleStorage.directory()` 回傳模組自己的資料夾，存匯入的腳本、shader 等檔案；設定值用可保存的 Property（寫在 `settings.json`），不放這裡。`FlowModuleHost` 的 `ModuleDirectoryStorage` 以模組 id 為資料夾名稱，第一次呼叫時才建立，啟用模組不碰磁碟；不是單一路徑段的 id 拋錯。APFS 預設不分大小寫，只差大小寫的 id 共用資料夾。`FlowPlayer` 放在 `~/Library/Application Support/dev.lanstar.flow/Modules/`（見[保存位置](../settings.md#保存位置)）；Benchmarks 的 `FlowPlayer` 不提供，`storage` 拋 `.unavailable`。
- **測試**：`FlowTestSupport` 的 `RecordingComponentRegistrar` 記錄元件，其 `vocabulary`（`RecordingVocabularyRegistrar`）記錄 Property、Command 與按鍵綁定，`storage`（`TemporaryModuleStorage`）為暫存資料夾，釋放或行程結束時刪除；模組以 `registrar.context` 啟用，不需 Kernel。
- **版本**：與 App 一起建置，`FlowModuleAPI` 不需維持 ABI 穩定，可隨需求重構。
- **停用**：撤銷所有註冊即生效：`ComponentStore.removeAll(ownedBy:)` 移除元件、依反向順序執行該擁有者的 `onRevoke`，並使之前發出的 `ComponentRegistrar` 失效，模組留下的 context 之後註冊拋 `.revoked`；播放中的媒體隨即改選其他實作（見[啟用與停用](#啟用與停用)的播放中）。撤銷只移除註冊、保留 owner 的位置，重新啟用後恢復原本的偏好順序。

### Module UI

`FlowModuleUI`（`Packages/ModuleUI`）為模組與前端共用的 UI 契約；它匯入 SwiftUI，故不在 Core（見[匯入](packages.md#匯入)）。`FlowModuleAPI` 不匯入 SwiftUI，`FlowModuleUI` 以 `registry(_:)` 加 `ui` 存取子。

- **註冊**：`UIRegistry` 依 `UIPlacement`（`tab`、`settingsPanel`、`menu`、`osd`）註冊 `@MainActor` 建立 view 的 closure（型別抹除為 `AnyView`），名稱在模組內唯一；前端顯示時才呼叫。只能提供 `NSView` 的模組（如經 C ABI）以 `register(_:name:title:nsView:)` 註冊，由 `NSViewRepresentable` 包成 view，前端不分來源。
- **設定**：模組的 view 以環境值 `saveSetting`（`SaveSettingAction`）把可保存的 Property 寫入 `settings.json`，同內建頁面經 `UserSettings`（模組看不到 `FlowSettingsAPI`），寫入失敗由前端提示；`PlayerAPI.set` 只改執行期的值，不寫入檔案。`FlowUI` 在設定視窗的頁面提供，其他地方為 `nil`，view 改為唯讀顯示。同樣在設定視窗的頁面，環境值 `nodeFilesChanged`（`NodeFilesChangedAction`）經 `ModuleViewCatalog.nodeFilesChanged()` 更新 `render.node-types`，供模組自己的 view 改變節點類型列出的檔案後呼叫（如移除腳本）；經 importer 匯入時不需要。
- **檔案匯入**：`NodeType` 的 `.file` 參數只收已匯入檔案的名稱，`NodeType.files(for:)` 列出它們，`render.node-types` 的 `PlayerNodeType.files` 依參數名稱帶出。匯入以 `UIRegistry.register(_: NodeFileImporter)` 為每個類型與參數註冊（重複拋 `.duplicate`）：closure 把使用者選的檔案複製到模組的 `storage` 並回傳名稱；只有前端（設定視窗的開檔與拖放）呼叫，MCP、CLI 與 `flow://` 無從匯入路徑。前端經 `ModuleViewCatalog.fileImporters` 取得，`ModuleViewStore` 包裝的 importer 匯入後即以 `PlayerSession.publishNodeTypes()` 更新 `render.node-types`。
- **檔案清單**：模組自己匯入、每個檔案即一個節點類型的檔案（如使用者 shader），以 `UIRegistry.register(_: ModuleFileList)` 每個模組註冊一份（重複拋 `.duplicate`）：列出匯入的檔案（名稱、類型 id `File.nodeType`、標籤如 `//!HOOK`、類型的參數）、匯入（返回前註冊其類型）、移除，並可提供檔案所在的資料夾供前端在 Finder 中顯示。同 `NodeFileImporter` 只有前端呼叫；前端經 `ModuleViewCatalog.fileLists` 取得，以類型 id 寫入 `render.display-nodes`，同其他 Display 類型（見[設定視窗](../settings.md#設定視窗)）；為什麼沒有建立節點（如編譯失敗）列在統計。
- **撤銷**：`FlowPlayer` 以 `ModuleHost` 的 `RegistryProvider` 為每次啟用建立 `UIRegistrar`，經 `ComponentRegistrar.onRevoke` 與模組一起撤銷，移除它的 view、importer 與檔案清單。
- **前端**：`FlowPlayer.moduleViews`（`ModuleViewCatalog`，可觀察，只含 `FlowModuleUI` 型別）依模組的偏好順序、再依註冊先後列出 view，重新啟用的模組回到原位；撤銷的 view 自清單消失，顯示中的隨之關閉。`FlowUI` 依 placement 顯示，各自依清單順序；沒有模組註冊時不建立任何 view：
    - `settingsPanel`：設定視窗「模組」頁面的區段，每個一個。
    - `tab`：設定視窗側欄的頁面，接在內建頁面之後。主視窗只有影片，不設頁面；需要較大空間的模組設定（如腳本編輯）也屬設定。
    - `menu`：選單列的「模組」選單中，每個一個子選單，內容即選單項目；沒有時不顯示該選單。
    - `osd`：開啟媒體時疊在影片上（控制列之下），各自填滿影片區域；不接收點按，拖曳與雙擊照常作用於影片。
- **App**：不匯入 `FlowModuleUI`，只把清單交給 `FlowUI`（`SettingsView`、`PlayerCommands`、`PlayerView`）。

## 模組一覽

| 模組 | 註冊 | 說明 |
| --- | --- | --- |
| `FlowFile` | `FileSourceFactory`（`file`） | 本機檔案 `MediaSource` |
| `FlowNetwork` | `HTTPSourceFactory`（`http`、`https`）、`WebDAVSourceFactory`（`dav`、`davs`）、`SMBSourceFactory`（`smb`） | 見 [Network](#network) |
| `FlowFFmpeg` | `FFmpegDemuxerFactory`、`FFmpegVideoDecoderFactory`（`.software`）、`FFmpegAudioDecoderFactory`、`FFmpegSubtitleDecoderFactory` | 見 [FFmpeg](#ffmpeg) |
| `FlowVideoToolbox` | `VTVideoDecoderFactory`（`.hardware`） | 硬解（格式見 [`codecs.md`](../codecs.md#影像)；VP9 經 supplemental decoder，見 [VP9](engine.md#解碼策略)；AV1 限有 AV1 硬解的晶片，見 [AV1](engine.md#解碼策略)），IOSurface-backed 輸出，`FrameReorder` 依 POC 重排並修正 PTS；啟用時背景預熱；縮圖的 session 不標 realtime |
| `FlowDav1d` | `Dav1dVideoDecoderFactory`（`.software`） | 見 [Dav1d](#dav1d) |
| `FlowAVAudio` | `AVAudioEngineOutputFactory` | 見 [`audio.md`](audio.md) |
| `FlowCoreAudio` | `ExclusiveOutputFactory` | passthrough 的 Core Audio HAL 獨佔輸出，見 [Passthrough](audio.md#passthrough) |
| `FlowMetal` | `Metal4DisplayRuntime`（`metal4`：Display Graph、縮圖與 Frame Graph）、`MetalLayerPresenterFactory` | 見 [Metal 4](#metal) |
| `FlowLibass` | `LibassRendererFactory`（`libass`） | 見 [Libass](#libass) |
| `FlowEffects` | `ScalerNode`（`scale` 節點）、`SharpenNode`（`scaled` 節點）、`render.sharpen` | 見 [Effects](#effects) |
| `FlowGLSL` | 無 | GLSL 編譯為 MSL 的函式庫（`FlowUserShaders` 使用），見 [GLSL](#glsl) |
| `FlowUserShaders` | 每個匯入的使用者 shader 一個 Display 節點類型（`user-shader.<檔名>`） | 見 [UserShaders](#usershaders) |
| `FlowVapourSynth` | `VSRuntime`（`vapoursynth`）、節點類型 `vapoursynth.script`、`vapoursynth.path`、設定頁面 | 見 [VapourSynth](#vapoursynth) |
| `FlowSVP` | 節點類型 `vapoursynth.svp`、SVP Manager 的 socket、設定頁面（皆限裝有 SVP 時） | 依賴 `FlowVapourSynth`，見 [SVP](#svp) |

### Network

- `HTTPSourceFactory`（id `http`）：HTTP(S) 的 `MediaSource`，以 URLSession 實作，每個來源一個 session（不快取、ephemeral）。`open` 不連線；`connect()` 以 `Range: bytes=0-` 請求並等到回應：206 或帶 `Accept-Ranges: bytes` 的 200 且有長度時 `isSeekable`，長度取自 `Content-Range` 或 `Content-Length`；其他狀態（如 404）與連線錯誤即開啟失敗，只有中途斷線會重試（見下）。`Accept-Encoding: identity`，offset 即檔案的位元組。
- **讀取**：回應的 body 由 URLSession 的 delegate queue 推入 `HTTPResponseStream` 的 `SPSCRing`（Demux 執行緒為唯一的消費端，見[執行緒分級](engine.md#執行緒分級)），回應與結束以原子值發布一次；讀取端沒有資料時以 Mach semaphore 等待（`SourceWakeup`），不上鎖。讀過的資料保留 256 KiB，探測與容器檔頭的回讀不再連線；往前 512 KiB 內讀過去，更遠或往回超出保留範圍時取消請求、改從該處以 `Range` 請求。伺服器不支援 range 時不可 seek（`playback.seekable` 為 `false`），容器往回讀時從頭重讀。
- **背壓**：讀取端未取的資料超過 16 MiB 或 ring 的四分之三（4096 格；慢速連線的 chunk 小）時暫停（`URLSessionTask.suspend`）請求，取到 12 MiB 與半個 ring 以下再恢復，暫停播放不會下載整個檔案。暫停與恢復分屬兩條執行緒，各自寫入旗標後再檢查對方的條件，不會兩邊都不恢復。
- **重試**：讀取中斷線、逾時（30 秒沒有資料）、408／429／5xx 或 body 短於長度時，從讀取的位置重新請求，間隔 0.5 秒起倍增至 8 秒，連續 5 次沒有讀到資料才拋錯；`connect` 只重試中途斷線。資料晚到只是等待：播放停在原處、不結束也不出錯，資料到了就接著播。
- **中斷**：`cancel()` 設旗標並喚醒等待中的 `connect` 或讀取，它取消請求後拋錯（見[中斷](engine.md#中斷)）。
- **錯誤**：`HTTPSourceError` 的 `errorDescription` 為系統的說明（`URLError`、`HTTPURLResponse.localizedString(forStatusCode:)`），由提示顯示（見[錯誤](player-api.md#錯誤)）；`description` 為英文，供 log 與 `detail`。
- App 以 `NSAllowsArbitraryLoads` 允許 `http`。
- **WebDAV**：`WebDAVSourceFactory`（id `webdav`）以 `HTTPSource` 把 `dav`、`davs` 網址讀成 `http`、`https`（GNOME、Kodi 的寫法）：讀檔只需 range 請求，不用 `PROPFIND`。`url` 仍為原網址，相對網址據此解析。
- **認證**：網址的使用者與密碼（`dav://user:pass@host/…`，`http`、`https` 亦同）不放進請求，在伺服器要求時（Basic、Digest、NTLM）回應一次；錯誤或沒有時，伺服器的 401 使開啟失敗。

#### SMB

- `SMBSourceFactory`（id `smb`）：`smb://[domain;][user[:password]@]host[:port]/share/path`，以 libsmb2 在行程內讀 SMB 2／3，不掛載（`NetFS` 掛載後核心中的讀取無法中斷），不用 `libsmbclient`（GPLv3）。libsmb2 為 LGPL，以 `scripts/build-libsmb2.sh` 建成動態的 `smb2.framework`（見 [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)），只用 NTLMSSP 登入，不含 Kerberos（否則每次啟動另載 GSS、Kerberos framework）。網址沒有使用者時以 `Guest` 登入。網址不是共用資料夾中的檔案時 `open` 即失敗，否則不連線。
- **連線**：每次連線（`connect()` 與重新連線）先在另一條執行緒解析主機名稱（libsmb2 以阻塞的 `getaddrinfo` 解析，無法中斷；取消時任它完成，libsmb2 之後的解析由系統快取回答），再連線、登入、開檔並讀取大小；`connect()` 之後 `isSeekable`。
- **讀取**：libsmb2 的非同步 API 跑在讀取的執行緒，`run(until:)` 以 `poll` 同時等它的 socket 與取消用的 pipe（`PollLatch`），不另開執行緒、不上鎖。檔案以 1 MiB 的區塊（不超過伺服器的上限）讀進 `connect` 時配置的 5 個緩衝：讀取所在的區塊與其後 3 個同時請求，往前保留 1 個，探測與容器檔頭的回讀不再連線；讀到別處時請求該處，不再需要的請求任它完成後丟棄。讀取端不讀時不再請求，暫停播放不會下載整個檔案；穩定讀取時 Flow 的程式碼不配置記憶體。
- **重試**：連線中斷或 30 秒沒有回應時換新的連線，從讀取的位置再請求；新的連線解析不到主機、連不上或被拒（伺服器重新啟動、NAS 喚醒中）也再試，間隔與次數同 HTTP；`connect` 不重試。
- **中斷**：`cancel()` 寫入 pipe，等待中的 `connect`、讀取與重試的間隔即返回並拋錯（見[中斷](engine.md#中斷)）。
- **錯誤**：`SMBSourceError` 的 `errorDescription` 為 POSIX 錯誤的系統說明：libsmb2 由伺服器狀態對應（如找不到檔案或共用資料夾為 `ENOENT`），帳號或密碼錯誤為 `EAUTH`，連線錯誤為 socket 的 errno；`description` 為 libsmb2 的英文訊息。
- **測試**：`LoopbackSMBServer` 以 libsmb2 自己的 server API 在本機提供檔案，可停住讀取或中斷連線。

### FFmpeg

- `FFmpegDemuxerFactory`：自訂 AVIO 經 `MediaSource` 讀取，packet 零拷貝；`probe` 只讀檔頭 4 KiB，同 libavformat 對部分資料的規則，分數 ≤ 25（`AVPROBE_SCORE_RETRY`）視為不支援。開檔不呼叫 `avformat_find_stream_info`，只在檔頭不足時預讀 packet（見下）。`cancel()` 經 `AVIOInterruptCB` 與 AVIO 的讀取中斷（見[中斷](engine.md#中斷)）。`readAhead` 先讀到符合條件的 packet 並暫存，`readPacket` 依序先回傳，seek 時清空。edit list 與 `AV_PKT_DATA_SKIP_SAMPLES` 對應到 `Packet.isDiscardable`、`Packet.trim`。格式見 [`codecs.md`](../codecs.md#檔案格式)。
- **預讀**：檔頭不足時以 `readAhead` 讀 packet 補齊軌道，最多 256 個（含其他軌），仍不足的軌照原樣回報：
  - 容器以 packet 宣告串流（`AVFMTCTX_NOHEADER`：MPEG-TS、FLV）時讀到宣告完畢，開檔後才出現的串流不讀。
  - VP9、AV1、缺少 sequence header 的 MPEG-2、沒有設定記錄的 H.264／HEVC 讀到所需的 packet（見下）。
  - 沒有取樣率或聲道數的音訊（MPEG-TS 的 ADTS 與 LATM AAC）解碼第一個 packet 取得，同 `avformat_find_stream_info`；取解碼後的值，故隱式 HE-AAC 為 SBR 的取樣率。
  - MPEG-TS 沒有描述子的私有串流（type 0x06，FFmpeg 的 M2TS muxer 如此寫 AAC）讀到第一個 packet：libavformat 以內容探測 codec，完成後才回傳其 packet；探測為音訊者改列音訊軌，探測不出者仍為非影音軌，開檔多讀到上限。
- **設定記錄**：H.264／HEVC 的 `extradata` 只收 avcC／hvcC（configurationVersion 1）：MP4 的 box、Matroska 的 CodecPrivate 與 FLV 第一個 packet 皆是。Annex B 的 `extradata`（AVI、VfW 模式 Matroska）或沒有 `extradata`（MPEG-TS）時，取參數集（SPS、PPS，HEVC 另有 VPS 與帶 HDR10 metadata 的 prefix SEI）交由 CoreMedia 合成記錄，與 MP4 的寫法相同；MPEG-TS 取自第一個帶參數集的 packet。合成不了時留空，VideoToolbox 回 `.none`。
- **Annex B**：這些軌的 packet 在 Demux 執行緒由 start code 改為 4-byte 長度前綴，只動壓縮資料：
  - start code 皆為 3 或 4 bytes、buffer 可寫入（refcount 為 1）時原地改寫：4-byte start code 直接改成長度，3-byte 者少的 1 byte 由 buffer 結尾的 zero padding 補上，後面的 unit 往後移，`Packet.padding` 相應減少。不配置記憶體。
  - 其餘情形（unit 之間有多餘的 0、第一個 start code 前有資料、3-byte start code 多到超過 padding）複製到新 buffer，每個 packet 配置一次；libavformat 的 parser 切出的 access unit 很少如此。
  - 不另包 `CMBlockBuffer` 分段：解碼器只見連續的 `Packet.bytes`（見 [Zero-copy](engine.md#zero-copy)）。
- **MPEG-TS**（含 M2TS）：時間戳來自從任意值開始的時鐘（廣播的 PCR），中途可能重設（換節目、剪接、串接的檔案）或在 33 bits 回繞，沒有 index。libavformat 的時間戳搜尋假設全檔同一個時鐘，故 `ClockTimeline` 把檔案切成時鐘連續的段，`ClockReader` 依檔案位置搜尋：
  - **段**：媒體時間從預讀 packet 中最早的 PTS 起算（同 libavformat 的 `start_time`）。影音軌的 DTS（沒有時用 PTS）與該軌上一個 packet 相差超過 1 s 即為跳動：落在下一段的範圍時進入該段；在本段範圍內、且其他軌已讀到該時間時為空缺（如漏收），維持原段；否則開新段，接在本段影音的最晚結束之後，回繞則加 2^33、精確接續。同一段的軌共用一個偏移，影音同步不變；串流交錯而晚到的舊段 packet 仍屬舊段。字幕等稀疏的軌跟隨最新的段。每個 packet 只做比較與加法，開新段時才配置。
  - **開檔**：讀檔頭 256 KiB、檔尾 4 MiB 與其間平均分布的 15 個位置（取第一條影像軌的時間，沒有時取音訊軌）；相鄰兩點時間倒退，或每 byte 的時間偏離中位數 2 倍以上時二分，縮到 256 KiB 內即整段讀取以找出段的起點，最多讀 64 個位置，用完時其後不再取樣、直接讀檔尾。多節目時只有取樣軌所屬節目的影音軌決定段，其他節目的軌跟隨。時長為最後一段的結束；之後從頭重讀，預讀的 packet 丟棄。
  - **seek**：依媒體時間找到段，在該段的檔案範圍內依時間內插、二分到 256 KiB 內（同 libavformat 的搜尋），落點不一定在目標之前、也不一定是關鍵幀：讀到目標之後的第一個關鍵幀為止，從其前最後一個關鍵幀送出；沒有時每次往前 1、2、4… s 重 seek，到檔頭為止。
  - 開檔時漏掉的跳動（小於取樣間隔一半的倒退、或每 byte 時間在 2 倍內的順向跳動）在播放讀到時才開新段，之後的 seek 依新段，時長不變。
- **ADTS**（`.aac` 檔）：aac demuxer 的 packet 要等 `avformat_find_stream_info` 打開解碼器才有取樣率，否則 libavformat 不給時間戳、也不建 index、無法 seek，故由 `ADTSTimeline` 計時：
  - 每個 packet 的長度取自其 ADTS header（raw data block 數 × 1024 樣本、header 的取樣率；隱式 HE-AAC 為核心的取樣率，長度不變），PTS 為之前長度的和，以 28224000（各 ADTS 取樣率的公倍數，同 libavformat）為 timescale，精確不累積誤差。
  - 時長同 libavformat 的 `estimate_timings_from_bit_rate`：開檔預讀到 256 個 packet，依其位元組數與長度的比例乘上第一幀以後的檔案大小（ID3v2 tag 不計入）；預讀到檔尾時為精確值。VBR 的估算可能與實際長度略有出入，時長開檔後不再更新。
  - **seek**：讀取時每隔至少 1 s 記下一幀的檔案位置與時間；以 byte seek 跳到目標之前最後記下的幀，往後讀到涵蓋目標的幀（同 libavformat 的 `seek_frame_generic`），超出已記錄的範圍時一路讀過去並記下，落點逐幀精確。
  - **MPEG-TS 的 AAC**：FFmpeg 的 muxer 把多個 ADTS 或 LATM 幀放進一個 PES，只有第一個帶 PTS；libavformat 拆開後同樣不計時，故 `AACContinuation` 依幀長從前一幀的結束接續，seek 後從下一個帶 PTS 的幀起算。ADTS 的幀長取自 header；LATM（stream type 0x11，DVB、ISDB-Tb 廣播；不開 loas demuxer，libavformat 即標為 `aac_latm`）的 LOAS 幀不時帶 StreamMuxConfig，其間的幀沿用上一個，幀長為 (`numSubFrames` + 1) × 1024（或 960）樣本、核心的取樣率（`LATMFrame`），seek 後仍沿用。
- **HLS**：libavformat 的 hls demuxer 讀 playlist，經 `AVFormatContext.io_open` 由 `MediaOpenerIO` 以 `MediaOpener` 開啟 variant playlist 與 segment，各為一個 `MediaSourceIO`，網路 I/O 仍在 `FlowNetwork`（hls demuxer 只開內建 protocol 的 URL，故套用 `scripts/ffmpeg-hls.patch`，見 [C 函式庫](packages.md#c-函式庫)）：
  - **開啟**：`probe` 同其他格式，依 `#EXTM3U` 與 `.m3u8` 副檔名辨識；libavformat 拿到去掉 query 的完整 URL，據以解析 playlist 中的相對 URL。遠端 playlist 只能開 `http`、`https`，本機 playlist 另可開本機檔案。每個 segment 開關一次：沿用連線（`http_persistent`）要 FFmpeg 的 http protocol，故關閉。`EXT-X-BYTERANGE`（含 init section 的）以 `offset`、`end_offset` 限定讀取範圍，AVIO 的位置即來源的 offset，hls demuxer 對範圍起點的 seek 便不移動。加密（AES-128 的 `crypto` URL、SAMPLE-AES）不支援。
  - **variant**：multivariant playlist 的各 variant 皆列為軌，播放頻寬最高者（同 mpv `hls-bitrate=max`）：第一次讀取前捨棄其他 variant 的串流，hls demuxer 便不再抓它們的 playlist 與 segment（開檔時仍各讀第一個 segment），其影音軌標為預設。WebVTT 字幕 rendition 開得起來（需 webvtt demuxer），但 hls demuxer 不送出 cue，故列為非影音軌。
  - **時間**：媒體時間從第一個 packet 的 DTS 起算（hls demuxer 的 `first_timestamp` 亦然），直播也從 0 開始；segment 多為 MPEG-TS，AAC 同樣由 `AACContinuation` 接續。開檔時預讀到軌道齊全為止，不像 MPEG-TS 檔讀滿上限。
  - **seek**：時間加回起點、限制在 playlist 結尾之前（超過時 hls demuxer 失敗），hls demuxer 依 `EXTINF` 找到 segment、從其開頭的關鍵幀讀起，之後同 MPEG-TS 讀到目標前最後一個關鍵幀。
  - **直播**：沒有 `#EXT-X-ENDLIST` 的 playlist 沒有時長，`isSeekable` 為 `false`（見[狀態機與 Seek](engine.md#狀態機與-seek)）；hls demuxer 從倒數第 3 個 segment 開始，依 target duration 重新載入 playlist，等待時輪詢中斷。EVENT playlist 可 seek，時長為開檔時各 segment 的和。
  - **中斷與錯誤**：`cancel()` 另經 `MediaOpener.cancel()` 中斷連線中的開啟，並取消已開的來源；開檔期間 opener 被取消（開啟拋 `CancellationError`）時同 `cancel()`，不讓 hls demuxer 重試。hls demuxer 略過開不了的 segment；開檔失敗時錯誤帶上最後一個開啟或讀取失敗的來源的原因（如 segment 的 HTTP 404）。
- **Matroska**（含 WebM）：顯示幾何取自 DisplayWidth／DisplayHeight（像素長寬比）與 projection 的 roll（旋轉），HDR metadata 取自 Colour 元素（MasteringMetadata、MaxCLL／MaxFALL），皆經 libavformat 的 stream 欄位與 side data，與 MP4 同一條路；時間戳為毫秒。
- **字幕 preroll**：matroska demuxer seek 後從落點關鍵幀所在的 cluster 讀起，更早開始、仍在顯示的字幕 block 不再送出（mov 則重送涵蓋落點的 sample）。故啟用字幕軌時比照 mpv，`FFmpegDemuxer` 改從落點前至少 1 s 的關鍵幀讀起（依 index 取整到更早的關鍵幀）：落點 cluster 之前只送出在落點仍顯示的字幕 block，之後同直接 seek（影音從落點時間後的第一個關鍵幀開始），影音 packet 與不啟用字幕時相同。開始得更早的字幕 block 仍不重送。
- **VP9**：mov demuxer 只取 `vpcC` 的色彩欄位，Matroska 的 CodecPrivate 沒有 `vpcC`，故由 `FFmpegDemuxer` 合成 `vpcC`（見[核心協定](engine.md#核心協定)的設定記錄）：
  - 開檔時預讀到每條 VP9 軌的第一個關鍵幀為止；沒有則 `extradata` 留空，VideoToolbox 回 `.none`。
  - 解析該幀的 uncompressed header（superframe 取第一個子幀），取得 profile、bit depth、色度格式（RGB 為 `nil`，profile 1／3 可為 4:4:0，`vpcC` 無法表達 4:4:0 時留空）、matrix、range 與尺寸；level 依 VP9 level 表由尺寸與幀率估算。
  - 色彩以容器為準，容器未指定的 matrix、range 才取 header；primaries、transfer 只有容器提供。
- **AV1**：mov、matroska（含 WebM）、flv demuxer 的 `extradata` 即 av1C（不開 av1 parser，Demux 執行緒不逐 packet 解析），`AV1Header` 解析：
  - 開檔時先取 av1C 的前 4 bytes（profile、level、位元深度、色度取樣）與其 configOBUs，再同 VP9 預讀到第一個關鍵幀，取其 sequence header（色彩、最大畫面尺寸）與 HDR metadata OBU（MDCV、CLL）；關鍵幀沒有 sequence header 時沿用 av1C 的。
  - 色彩與 HDR metadata 以容器為準（colr、Matroska Colour、mdcv／clli），容器未指定的欄位與 range 才取碼流；sRGB 與 identity matrix 為 RGB，色度格式為 `nil`。
  - FFmpeg 的 mpegts demuxer 不認 AV1，MPEG-TS 的 AV1 不支援。
- **色度格式**（見[核心協定](engine.md#核心協定)）：H.264／HEVC 取自 avcC 的 SPS 與 hvcC 的 `chroma_format_idc`（identity matrix 的 4:4:4 為 RGB，即 `nil`），VP9 取自關鍵幀的 header，AV1 取自 sequence header；VP8、MPEG-1 與 studio 以外的 MPEG-4 Part 2 依規格只有 8-bit 4:2:0；MPEG-2 取自 sequence extension 的 `chroma_format`，`extradata` 沒有時同 VP9 預讀到第一個關鍵幀；MPEG-TS 的尺寸取自 sequence header，容器未指定的色彩取自 sequence display extension。libavformat 有 pixel format 時改用其描述：RGB、調色盤、Bayer、XYZ、硬體格式為 `nil`，扣除 alpha 只剩一個分量為單色，其餘依 `log2_chroma_w`／`log2_chroma_h`。
- **色度位置**：容器與碼流都未標示時取編碼的預設，同 libavcodec 的解碼器：H.264／HEVC 的 4:2:0 為 left（`chroma_sample_loc_type` 推定為 0），MPEG-2 的 4:2:0 為 left、4:2:2／4:4:4 為 top left，MPEG-1 為 center，MPEG-4 Part 2 為 left；VP8、VP9、AV1 沒有預設，仍為未指定。同一碼流在 MKV 與 MPEG-TS 因此相同。H.264 碼流的標示由 Flow 讀 SPS，不取 CoreMedia 的（它把 top left 讀成 center）。
- **重排序深度**（見[核心協定](engine.md#核心協定)）：H.264／HEVC 取自 avcC／hvcC 的 SPS，含由參數集合成的記錄；其他編碼為 `nil`。
- **MPEG-4 Part 2**：mov demuxer 清除畫面尺寸、留給 `avformat_find_stream_info`，故取自 `extradata` 的 video object layer header（rectangular）。
- **聲道排列**（見[核心協定](engine.md#核心協定)）：取自 `ch_layout`，native order 為 `.positions`，custom order 能無損轉為 native 時亦然，其餘為 `.unknown`；MP4 的 AAC 開檔時只有聲道數，位置由解碼器讀 AudioSpecificConfig 得知。`block_align` 對應 `blockAlign`。
- `FFmpegAudioDecoderFactory`：libavcodec 解碼，libswresample 重取樣到輸出格式；只讀 `Packet` 的契約欄位，任何 demuxer 的 packet 都照樣修剪。`AudioFormat.channelLayout` 與 `blockAlign` 交給 libavcodec，碼流不帶聲道位置的編碼（如 PCM）依它降混；`.unknown` 時套用 FFmpeg 依聲道數的預設排列。格式見 [`codecs.md`](../codecs.md#音訊)。
- **Passthrough 封裝**：`FFmpegAudioDecoderFactory.passthroughFormat(for:)` 回報 AC-3、E-AC-3、DTS、TrueHD 的 IEC 61937 burst 格式（AC-3、DTS 為來源取樣率雙聲道，E-AC-3 為四倍取樣率，TrueHD 為 192 kHz 八聲道；DTS 只送核心，故取樣率須為核心的取樣率）。`make` 收到該格式時以 libavformat 的 spdif muxer 封裝、不解碼，經自訂 AVIO 寫出，每個 16-bit word 寫成一個樣本；略過可捨棄的 packet，flush 時重建 muxer，丟掉未湊滿的 E-AC-3、TrueHD burst（見 [Passthrough](audio.md#passthrough)）。
- `FFmpegVideoDecoderFactory`：libavcodec 軟解（`AV_CODEC_CAP_DR1` 者），直接解碼到 IOSurface buffer，見[解碼策略](engine.md#解碼策略)；格式見 [`codecs.md`](../codecs.md#影像)。
- 解碼器共用 `CodecContext`（找解碼器、extradata、`pkt_timebase` 與開啟）與 `ScratchPacket`（重用的 `AVPacket`，不複製地指向 `Packet`，見 [Zero-copy](engine.md#zero-copy)）。
- `FFmpegSubtitleDecoderFactory`：libavcodec 的文字字幕解碼器（`AV_CODEC_PROP_TEXT_SUB`）輸出 Matroska 格式的 ASS 事件行，原樣放進 `ASSEvent.line`，`subtitle_header` 為 `assHeader`：ASS 為 Matroska CodecPrivate 的 script header，tx3g 由 `SubtitleFormat.extradata` 的預設樣式轉成，SRT、WebVTT 為 libavcodec 的預設 header。空的 sample（cue 間的空白）不產生事件。格式見 [`codecs.md`](../codecs.md#字幕)。
- **字幕軌與附件**：字幕串流列為 `Track.Format.subtitle`；附件串流（如字型）以 `Demuxer.attachments` 回報，檔名與 MIME type 取自串流的 metadata。
- package 依賴只有 FFmpeg 的 XCFramework 與契約（`FlowModuleAPI`、`FlowMedia`、`FlowDiagnostics`）；C 型別不越過模組邊界。
- 新增其他解碼器＝新增模組實作 `VideoDecoderFactory` 或 `AudioDecoderFactory`，選擇與 fallback 由 `FlowEngine` 處理；影片解碼器從配對 runtime 的 `acceptedPixelFormats`（`accepting`）選輸出排列，沒有可用的排列時回 `.none`（見[解碼策略](engine.md#解碼策略)）。

### Metal

- **命名**：不依賴 Metal 4 API（`MTL4*`）的型別以 `Metal` 為前綴（`MetalModule`、`MetalError`、`MetalPresenter`、`MetalLayerPresenter`、`MetalVideoView`、`MetalDisplayStatistics`），依賴者以 `Metal4` 為前綴（`Metal4Context`、`Metal4DisplayRuntime`、`Metal4DisplayConnection`、`Metal4DisplayPipeline`、`Metal4ImageRenderer`、`Metal4FrameSegment`、`Metal4ShaderNode`、`Metal4SamplerNode`、`Metal4FilterNode`）；runtime id 為 `metal4`，presenter id 為 `metal.layer`。
- **Runtime**：`Metal4DisplayRuntime` 實作 `DisplayRuntime`，接受本模組的 presenter，`acceptedPixelFormats` 為所有 `VideoPixelFormat`（見 [DisplayRuntime](rendering.md#displayruntime)）；另實作 `ImageRuntime`，以 `Metal4ImageRenderer` 畫[縮圖](engine.md#縮圖)；兩者都經 `DisplayEncoder` 編碼。同一個 runtime 也實作 `FrameRuntime`（見下方 Frame Graph），三者共用 `Metal4Context`。
- **Presenter**：`MetalLayerPresenter`（`MetalVideoView` 由 `makeSurface()` 提供）；`OffscreenPresenter` 以 `@_spi(Benchmark)` 開放，僅供 Benchmarks 自行註冊（見 [`benchmark.md`](../benchmark.md#基礎設施)）。
- **Shader ABI**：`Shaders/Include/Flow/`（`ShaderABI.h`：紋理／buffer 索引、function constant、`DisplayUniforms`、`OverlayUniforms` 與使用者 shader 每幀的 `FlowFrameInfo`，Metal 與 Swift 共用同一份，Swift 經 C target `FlowShaderABI` 匯入；`FlowShader.h`：含 `ShaderABI.h` 與 sampler 函式的 `flow_sample` 宣告；`Color.h`：轉換函式），供內建 shader 與依賴 `FlowMetal` 的模組使用（第三方模組用 SDK 的副本，見 [SDK](#sdk)）：`MetalLibraryPlugin` 建置期把 package 自身的 `Shaders/` 編譯為 metallib，include path 含依賴 package 的 `Shaders/Include`；sampler 函式以 `FLOW_SAMPLER(name)` 在編譯期檢查簽名。執行期編譯的 MSL 不能 `#include`，plugin 另把這些標頭以文字放進 `FlowMetal` 的 bundle，`Metal4ShaderABI.header()` 回傳展開 include 後的全文。破壞性變更遞增 `FLOW_SHADER_ABI_MAJOR`（`Metal4ShaderABI.major`）。
- **`FlowFrameInfo`**：來源尺寸（mpv `input_size`）、影片在輸出中的尺寸（`target_size`）、`tex_offset`（不裁切，為 0）、pipeline 畫過的幀數（`frame`）、每幀一個 [0, 1) 的亂數（`random`）與來源的轉移函數（`FLOW_TRANSFER_*`），48 bytes，與 GLSL std140 的配置相同；`DisplayEncoder` 每幀算出，節點以 `Metal4NodePass.storeFrameInfo(at:)` 寫進自己的 uniforms（offset 為 16 的倍數）。欄位只追加、`FLOW_TRANSFER_*` 不變，與 `FLOW_SHADER_ABI_MAJOR` 無關：外部模組的節點依 `FlowMetal4NodePass` 附的長度讀取。
- **節點**：模組的節點實作 `Metal4ShaderNode`，sampler 實作 `Metal4SamplerNode`，Frame Graph 的節點實作 `Metal4FilterNode`（`runtime` 皆預設為 `Metal4DisplayRuntime.runtimeID`，見 [DisplayRuntime](rendering.md#displayruntime)），自帶 shader 的模組以 plugin product `MetalLibraryPlugin` 把自身的 `Shaders/` 編譯為 `<target>.metallib`。
- **Frame Graph**：連續的 `Metal4FilterNode` 組成一段 `Metal4FrameSegment`（見 [Frame Graph](rendering.md#frame-graph)），每個輸入幀一個輸出幀、時間不變：
    - **需求**：接受第一個節點的 `pixelFormats`，`heldInputFrames` 為 0（輸入幀只在 `next()` 內持有）。`makeSegment` 依序以前一個節點的輸出規格呼叫各節點的 `prepare(input:device:)`，取得其輸出規格並編譯 pipeline state；節點不是 `Metal4FilterNode`、不讀前一個的排列或改變幀率時拋錯，該段即被略過。
    - **Zero-copy**：輸入幀的各平面直接取自其 IOSurface，輸出寫進段自己的 `PixelBufferPool`（至多 `maxHeldFrames` 個 buffer，用完時等下游釋放），平面紋理依 IOSurface 快取（`SurfaceTextureCache`，同顯示）；節點之間寫段自己的 private 紋理。
    - **編碼**：每幀一個 command buffer、一個 compute encoder，節點依序 `encode`（`Metal4FramePass` 帶輸入與輸出的平面），第二個起每個節點之前一道 dispatch barrier；段有自己的 `MTL4CommandQueue` 與 residency set。
    - **完成**：`next()` 以 commit 的 feedback handler resume continuation 等 GPU 完成，不阻塞執行緒；GPU 錯誤即拋錯（段被 bypass）。每段一次只有一幀在 GPU 上，故快取剔除的紋理立即離開 residency set。

### Effects

依賴 `FlowMetal` 的 Display Graph 節點（縮放器、銳化），以 Metal 實作（不用 MetalFX）；演算法依公開文獻，不移植 mpv、libplacebo 的程式碼。啟用時只建立節點，pipeline state 在 plan 第一次用到時於背景編譯（見[編譯](rendering.md#編譯)），節點的 `prepare` 可在任何執行緒（Render 除外）同時呼叫，shader library 只在鎖內載入一次。

兩者皆為 sampler（`Metal4SamplerNode`，見 [DisplayRuntime](rendering.md#displayruntime)）：`Shaders/` 只有 `[[visible]]` 函式（`effects_scale`、`effects_sharpen`），由 `flow_display` 連入，不另成 pass。

- **縮放器**：`ScalerNode`，掛在 `scale`，以 `render.scale` 選用（見 [Hook Points](rendering.md#hook-points)），偏好順序即下表（`auto` 取第一個）；在 hook 的光域縮放。濾波器以 function constant 特化，半徑與 cubic 參數每幀寫入 uniforms；EWA 的權重表在建立節點時配置，uniforms 帶其位址。每個輸出像素為支撐範圍內輸入 texel 的加權和，以權重和正規化；降頻時濾波器隨比例放寬（antialiasing），每軸最多 32 taps。

| id | 濾波器 | 半徑 |
| --- | --- | --- |
| `lanczos` | Lanczos 3 lobe，可分離 | 3 |
| `ewa-lanczos` | jinc 加 jinc 窗，徑向（EWA），權重查表 | 3.2383 |
| `spline36` | Spline36 | 3 |
| `catmull-rom` | cubic，B = 0、C = 0.5 | 2 |
| `mitchell` | cubic，B = C = 1/3 | 2 |

- **銳化**：`SharpenNode`，掛在 `scaled`，演算法同 AMD FidelityFX CAS（MIT）：十字 5 taps 的反銳化遮罩，負瓣依 3×3 鄰域的對比縮小，邊緣不振鈴、平坦處不放大雜訊；超過 SDR 白的光視為白。強度為 Property `render.sharpen`（0–100，對應 CAS 的 sharpness 0–1，由本模組登記、可保存），以 `NodeDescriptor.properties` 讀取：0 時 `configure` 拋錯、不加步驟，plan 與無銳化相同；其他值由 `configure` 放進此 plan 的狀態，改變時 plan 不變但建新 pipeline（見 [Hook Points](rendering.md#hook-points) 的參數）。

### Libass

- `LibassRendererFactory`：以 libass 把 ASS 事件畫成 overlay 影像，見[渲染](subtitles.md#渲染)。
- package 依賴只有契約（`FlowModuleAPI`、`FlowMedia`、`FlowDiagnostics`）與 `scripts/build-libass.sh` 產生的 XCFramework：libass、FreeType、HarfBuzz 合為一個靜態函式庫，FriBidi（LGPL）為動態 framework，隨 App 放在 `Contents/Frameworks/`（見 [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)）。FreeType 與 HarfBuzz 以 `-Os` 建置，並拿掉 libass 用不到的功能（彩色字形、繪製、字形名稱、HarfBuzz 的 FreeType font funcs 等，清單在腳本）；系統每個字型家族的多語系排版與光柵化結果與完整功能逐位元相同。

### Dav1d

- `Dav1dVideoDecoderFactory`（id `dav1d`）：以 dav1d 軟解 AV1（VideoToolbox 不解的 profile 與沒有 AV1 硬解的晶片），直接解碼到 IOSurface buffer，見[解碼策略](engine.md#解碼策略)；格式見 [`codecs.md`](../codecs.md#影像)。
- package 依賴只有契約（`FlowModuleAPI`、`FlowMedia`、`FlowDiagnostics`）與 `scripts/build-dav1d.sh` 產生的 XCFramework：dav1d（BSD-2-Clause）為靜態函式庫，8／10-bit（`-Dbitdepths=8,16`）、NEON assembly，以 `-Os` 建置（比 `-O2` 小 82 KB，解碼時間相同）。

### GLSL

- `GLSLCompiler.compile`：把 Vulkan GLSL（mpv 使用者 shader 前置內建定義後的形式）的 fragment 或 compute shader 編譯為 MSL 4.0 與綁定資訊 `MSLShader`：glslang 編譯為 SPIR-V，SPIRV-Cross 轉為 MSL，`main` 改名為呼叫端給的 entry point。無 `#version` 時視為 `#version 450`；`defines` 前置為 `#define`；`#include` 一律拒絕，不讀檔案。
- 綁定：不在 block 中的 uniform 合為 uniform block `FlowUniforms`，資源可不寫 `layout(binding)`。MSL 的 texture、sampler、buffer 索引由 SPIRV-Cross 各自從 0 編號（不依宣告順序），entry point 用不到的資源不綁定、不列出；storage image 的 access 依 `readonly`、`writeonly`，未標示時依 shader 是否讀寫；block 成員的位移與矩陣的欄距依 GLSL 的 layout（SPIRV-Cross 以補位、`packed_` 與加寬的矩陣型別讓 MSL 相同，如 std140 的 `mat2` 為 `float2x4`）；texel buffer 為 MSL 的 `texture_buffer`，沒有 sampler。名稱為 GLSL 的名稱：SPIRV-Cross 會改名與 MSL 關鍵字相同的識別字（`bias` 成為 `bias0`）。
- 錯誤為 `GLSLError`，附 glslang 的 log 或 SPIRV-Cross 的訊息。每次呼叫都完整編譯，可在任意執行緒呼叫，結果由呼叫端快取；`GLSLCompiler.translatorVersion` 為兩者的版本，供快取的鍵。
- package 依賴只有 `scripts/build-glslang.sh` 產生的 XCFramework：glslang（只含 GLSL 輸入，不含 SPIRV-Tools）與 SPIRV-Cross（只含 GLSL、MSL backend 與 C API）為靜態函式庫，以 `-Os` 建置、符號全部隱藏（Homebrew 的 VapourSynth plugin 可能把另一份 glslang 載入同一行程）；兩者以 dead strip 連結進執行檔約 3.3 MB。

### UserShaders

`FlowUserShaders` 讓使用者以 mpv／libplacebo 的 `//!` 指示詞寫 shader：`.glsl` 經 `FlowGLSL` 轉為 MSL，`.metal` 依 Flow Shader ABI 直接以 MSL 撰寫；兩者共用解析、hook 語意與節點 `UserShaderNode`（`Metal4ShaderNode`），可在 `render.display-nodes` 混排。依賴 `FlowMetal`（runtime 模組）與 `FlowGLSL`（語言前端，見[依賴方向](packages.md#依賴方向)），以 `FlowModuleUI` 提供檔案清單。

- **匯入**：檔案放在模組的 `ModuleContext.storage`（`~/Library/Application Support/dev.lanstar.flow/Modules/dev.lanstar.flow.user-shaders/`，見[保存位置](../settings.md#保存位置)），以檔名為名稱，同名時取代。匯入、列出（含類型 id、`//!HOOK` 與 `//!PARAM`）與移除經模組的 `ModuleFileList`（見 [Module UI](#module-ui)）只交給「處理」頁面（見[設定視窗](../settings.md#設定視窗)），不是 Property 或 Command，MCP、CLI、`flow://` 無法匯入任意路徑。匯入時先解析，失敗即拒絕並說明原因；Finder 中改寫或加入的檔案，在頁面列出檔案時於背景重新解析並重新註冊。
- **類型**：每個匯入的檔案註冊為一個 Display 節點類型（[節點類型與參數](rendering.md#節點類型與參數)）：id `user-shader.<檔名>`、title 為檔名、參數為 `//!PARAM`（`ENUM` 為 `.choice`，值為選項名稱），移除檔案即 `unregister`；使用者以 `render.display-nodes` 的項目使用（同 mpv `glsl-shaders`），每個實例有自己的參數與 storage，同一 shader 可用多次。啟用時在背景解析各檔（含 `//!TEXTURE` 資料）後註冊，之前的項目以類型不存在略過、註冊後即建立。解析失敗或參數不合 `NodeType.parameterProblem`（如 `//!PARAM type`）的檔案仍註冊同 id、無參數的類型，其 `make` 拋出原因，故列在統計。覆寫匯入即重新註冊，使用中的實例隨之重建。
- **節點化**：每個 pass 在每個 `//!HOOK` 上各成為一個節點，獨占一個 pass（同 mpv，見 [Hook Points](rendering.md#hook-points)），id 為 `<名稱>#<pass>@<HOOK>`。mpv 名稱對應 hook：`LUMA`、`CHROMA`、`ALPHA`、`RGB`、`XYZ` 為 `plane`，`CHROMA_SCALED`、`ALPHA_SCALED` 為 `plane-scaled`，`NATIVE`、`MAIN`（`MAINPRESUB` 同 `MAIN`）、`LINEAR`、`SIGMOID`、`PREKERNEL`、`POSTKERNEL`、`SCALED`、`OUTPUT` 為同名的 hook；其他名稱不產生節點並記 log。`//!BIND` 的 `HOOKED` 與所掛 hook 的名稱為輸入，兩者都不綁定的 pass 不讀輸入（`NodeDescriptor.readsInput` 為 false，不計讀取量、輸入的紋理可提早釋放），其餘依[紋理表](rendering.md#紋理表)綁定，`//!SAVE` 所掛 hook 的名稱即取代畫面。同一 hook 先執行模組節點，再依 `render.display-nodes` 的順序執行實例的節點。
- **建置**：`make` 在核心的背景執行緒（見[節點類型與參數](rendering.md#節點類型與參數)的 Display 實例）同步轉譯並編譯所有 pass，期間畫面照舊；某個 pass 失敗時 `make` 拋錯，略過整個實例，原因列在統計與「處理」頁面該 shader 的列下。一般與 `DYNAMIC` 參數改值時 `update` 回 `true`，沿用節點；`CONSTANT`／`DEFINE` 改值時回 `false`，以新值 `make`，完成前沿用舊的。`.metal` 須以 `//!FLOW <major>` 宣告 `FLOW_SHADER_ABI_MAJOR` 或前一版；`.metal` 的 `//!BUFFER` 不支援，含它的 shader 略過。
- **`.glsl`**：宣告 mpv 前置定義對應的 `flow_*` 識別字（每個綁定的 `sampler2D`、`NAME_pos`、`NAME_map`、尺寸、倍率等），接 `UserShaderGLSL.preamble`、`#line` 與本體，再產生呼叫 `hook()` 的 `main`，以 compute shader 交給 `FlowGLSL`；綁定位置取自反射。
- **`//!TEXTURE`**：常數紋理（1D／2D／3D）在 `make` 時建立一次，同一實例的 pass 共用，以 `NAME` 或 `NAME_tex(pos)` 取樣，`//!FILTER`、`//!BORDER` 為其 sampler；資料同 libplacebo：`16f` 以 32-bit float 寫在檔案、存為半精度，3 個分量時補上為 1 的 alpha。`//!STORAGE` 的為 storage 紋理，同 libplacebo 宣告為帶格式的 `image1D`／`image2D`／`image3D`（整數為 `uimage`、`iimage`），以 `NAME` 經 `imageLoad`／`imageStore` 讀寫；沒有資料時為 0。3 個分量的無法寫入，同一 pass 既讀又寫的須為 GPU 可讀寫的格式（`MTLReadWriteTextureTier`），否則略過該 shader。
- **`//!BUFFER`**：同 libplacebo 為不具名的 uniform block（std140），`//!STORAGE` 時為 storage block（std430、`coherent`），`//!VAR` 的變數以名稱直接使用；資料為空時為 0，否則長度須等於該配置到最後一個變數的結尾，不符時略過該 shader。
- **Storage**：storage 紋理與 buffer 在 `make` 時建立一次，同一實例的 pass 共用，內容跨 pass 與幀保留（同 libplacebo）：seek、換片與一般參數改值不重設，重新 `make`（新的實例、`CONSTANT`／`DEFINE` 改變或重新匯入）時重設。Runtime 只依 plan 的紋理排序 pass，故 kernel 用到 storage 的 pass 在 dispatch 前自加 barrier，等同一幀之前的 pass（前一幀由每幀開頭的 barrier 等候）；uniform block 只讀，不加。紋理與 buffer 放在節點的 residency set。
- **`.metal`**：前置 `Metal4ShaderABI.header()` 與 GLSL 型別名（`vec4`、`textureLod`、`textureGather` 等），本體與同一份前置定義放進產生的 struct，`hook()` 與輔助函式成為其成員，因此以同樣的名稱讀取 `HOOKED_tex`、`frame` 與參數；kernel 填好 struct 後呼叫 `hook()`。`//!TEXTURE` 的 `NAME` 為 `texture1d`／`texture2d`／`texture3d`（元素依格式為 `float`、`uint` 或 `int`），常數紋理以 `NAME_tex(pos)` 依其 sampler 取樣，storage 紋理為 `access::read_write`（格式須可讀寫），以 `NAME.read`／`NAME.write` 讀寫。綁定固定：uniforms 在 buffer 0，第 i 個綁定在 texture i（常數紋理的 sampler 在 sampler i），輸出在其後。`//!COMPUTE` pass 另可讀 `thread_position_in_grid`、`thread_position_in_threadgroup`、`threadgroup_position_in_grid` 並寫 `out_image`；放進 struct 故不能宣告 threadgroup 記憶體與 program scope 的常數。
- **Kernel**：沒有 `//!COMPUTE` 的 pass 一個 thread 寫一個輸出像素（16×16 的 threadgroup）；`//!COMPUTE bw bh [tw th]` 依 block 數 dispatch threadgroup。取樣為 linear、clamp to edge，LOD 0。
- **Uniforms**：每幀寫進 `Metal4NodePass` 的 256 bytes：`FlowFrameInfo`，每個綁定的座標位移（兩個一組的 `vec4`）與倍率（四個一組的 `vec4`），再接一般與 `DYNAMIC` 的 `//!PARAM`（各 4 bytes，float 或 32-bit 整數）；GLSL 的 std140 與 MSL 對齊相同。放不下時略過該 shader。`NAME_pos` 為輸出像素中心加上位移：同 libplacebo 以整張畫面對應，位移為 0；`//!OFFSET ALIGN` 時輸出對齊來源，位移為綁定紋理 offset 的負值（正規化）；`NAME_rot` 同 libplacebo 為單位矩陣。`linearize`／`delinearize` 依 `FlowFrameInfo` 的來源轉移函數（同 `flow::linearize`），每個 hook 皆同，縮放光域中亦然（同 libplacebo）；SDR 為零黑位的 2.4 次方，libplacebo 的 BT.1886 另含對比 1000:1 的黑位。
- **求值**：`configure` 以輸入、`NodeContext.bindings` 與實例的參數（`NodeContext.arguments`）求 `//!WHEN`、`//!WIDTH`、`//!HEIGHT`：`HOOKED` 與所掛 hook 為輸入，`OUTPUT` 為 `NodeContext.scaledSize`，`//!TEXTURE` 為其尺寸，其他名稱取自 `NodeContext.bindings`：pass 未 `//!BIND` 的也加進 `NodeDescriptor.bindings` 以取得尺寸（同 libplacebo 可讀任何紋理），`NATIVE_CROPPED` 即 `NATIVE`（Flow 不裁切），不存在時略過；`//!WHEN` 為 0 時略過。一般與 `DYNAMIC` 參數的值放進此 plan 的狀態，由 `encode` 寫入 uniforms；改值時重新編譯，plan 不變也建新 pipeline（PSO 取快取，見 [Hook Points](rendering.md#hook-points) 的參數）；`CONSTANT`／`DEFINE` 編進原始碼，改值時建立新的節點。輸出為 `rgba16Float`；offset 為輸入的減去 `//!OFFSET`（畫面移動的輸出像素，以輸出尺寸正規化），`ALIGN` 與 `//!SAVE` 存成其他名稱者為 0（對齊來源），同 libplacebo。
- **與 mpv 比對**：`Packages/Composition/Tests/FlowCompositionTests/ShaderGoldens/` 的手寫 shader 涵蓋各 hook、`//!BIND`／`//!SAVE`（含不讀輸入的 pass）、`//!WIDTH`／`//!HEIGHT`、`//!OFFSET`、`//!WHEN`、`//!PARAM`、`//!COMPUTE` 的 shared memory、`//!TEXTURE` 與 `//!BUFFER`、storage（跨 pass 的 storage 紋理與 buffer）；`UserShaderGoldenTests` 以出貨的 player 在 offscreen 畫出 `clip.mp4`（4:2:0 無損 H.264）的第一幀，與 mpv gpu-next 的截圖比對 R'G'B' 的 PSNR（至少 40 dB，8-bit 捨入約 50 dB；`cases.json` 可指定 `render.scale` 與 `render.scale-light`（`gamma` 或 `sigmoid`：gpu-next 只經 sigmoid 以線性光放大），縮放光域中呼叫 `linearize` 的 case 因上述黑位差異為 34 dB）。改 shader 或 `cases.json` 後以 `scripts/make-shader-goldens.py` 重新產生（需 mpv、ffmpeg）；`--popular DIR` 下載 FSRCNNX、RAVU、Anime4K、ArtCNN、KrigBilateral、SSimSuperRes 並在 DIR 產生 golden（不提交），`FLOW_POPULAR_SHADERS=DIR` 時一併比對。
- **快取**：`~/Library/Caches/dev.lanstar.flow/UserShaders/`：GLSL 轉出的 MSL 與綁定（`<雜湊>.json`，鍵另含 glslang 與 SPIRV-Cross 的版本 `GLSLCompiler.translatorVersion`；uniform 配置與 dispatch 取自 pass，不快取），與每個 shader 的 `MTL4Archive`（以 `MTL4PipelineDataSetSerializer` 收集，該 shader 的 pass 都編譯完成後寫入，下次以 `MTL4Archive.makeComputePipelineState` 取得；系統或驅動更新後不再相符時重新編譯並寫回），鍵為原始碼的 SHA-256 加上快取與 Shader ABI 的版本；記憶體中的 pipeline state 以弱參照快取，節點持有期間同一原始碼的其他實例沿用，隨節點釋放。快取可隨時刪除，故放 Caches 而非模組的 storage。
- **未觸發**：清單中的 hook 不存在時（如縮放光域為 gamma 時的 `LINEAR`、Y'CbCr 來源的 `RGB`），`FlowGraph` 略過該節點並記下原因（log 與 `PlayerStatistics.nodes`），該 shader 沒有其他 pass 改變畫面（只有 `//!SAVE` 的 pass 不算）時，統計 OSD 列出原因，「處理」頁面的列與流程以警告標示，播放照常。
- **逾時**：各 pass 合計持續比一幀顯示得久時，核心 bypass 該實例的所有節點，之後自動再試，參數或節點改變時立即再試（見[編譯](rendering.md#編譯)）。
### VapourSynth

以使用者用 Homebrew 安裝的 VapourSynth 執行匯入的 `.vpy` 腳本，作為 Frame Graph 的節點。

- **安裝**：不隨 App 附帶：Cask 以 `depends_on formula: "vapoursynth"` 一併安裝（含 Python、zimg），DMG 的使用者自行 `brew install vapoursynth`（見 [`installation.md`](../installation.md)）。不在 App 內安裝，也不放進 App bundle（會破壞簽章、更新時被替換）。
- **尋找**：`VapourSynthLocator` 找 `libvsscript.dylib`：可保存的 Property `vapoursynth.path` 不為空時只看該路徑（`~` 展開），否則依序找 Homebrew 的 `opt/vapoursynth/libexec/lib/python3.N/site-packages/vapoursynth/`（formula 自己的 venv）與 `lib/python3.N/site-packages/vapoursynth/`（`pip install`），N 大者優先。VS 為 Python 套件，使用該 `site-packages` 所屬的 `bin/python3.N`；版本取自旁邊的 `vapoursynth-<版本>.dist-info`，不必載入。`~/.config/vapoursynth/vapoursynth.toml`（或 `$XDG_CONFIG_HOME/vapoursynth/`）沒有記錄該函式庫與 Python 時，以該 Python 執行 `-m vapoursynth config` 寫入：VSScript 自己執行時用的是 App 的 `PATH`，沒有 Homebrew。
- **啟用**：只登記 `vapoursynth.path` 與設定頁面，不碰磁碟也不載入函式庫（PERF-02）。尋找在背景的序列 queue 執行（可能執行 Python，故不佔 cooperative pool，兩次 `vapoursynth config` 也不同時寫入），找到 VS 與 Python 才註冊 `VSRuntime` 與節點類型；找不到時模組仍啟用、不註冊，設定頁面列出原因。`vapoursynth.path` 改變時重新尋找；已註冊的不撤銷，之後找不到時，該類型的段在建立時以原因失敗。
- **載入**：第一個段（或設定頁面列出 plugin 時）才以 `dlopen` 載入 VSScript 並啟動 Python（M4 Max warm 約 35 ms、footprint +12 MB），不執行腳本就不付。Python 無法卸載，行程只載入一個 VapourSynth，換用其他路徑須重新啟動 Flow，設定頁面列出原因。不設環境變數：VSScript 以 `vapoursynth.toml` 記的 Python 為 program name，Python 由它找 venv 與 `site-packages`；從終端機啟動時繼承的 `PYTHONHOME`／`PYTHONPATH` 仍生效。
- **同進程**：VS、Python、plugin 與 `.vpy` 都在 Flow 行程內執行，不用 helper 與 IPC（ADR 28）；Homebrew 的 dylib 不是 Flow 的 Team ID 簽章，靠 App 停用 library validation 載入（見[模組模型](#模組模型)）。plugin 或 Python 崩潰會使 Flow 結束。使用 JIT 的 plugin 另需 `com.apple.security.cs.allow-jit`，未加。
- **全域狀態**（R82、Homebrew 實測）：啟動 Python 只依環境變數設定 `LC_CTYPE`（`setlocale(LC_CTYPE, "")`）：從 Finder 或 `open` 啟動時沒有 `LANG`，維持 `C`；從終端機啟動時隨 `LANG` 等（如 `en_US.UTF-8`）。`LC_NUMERIC` 等其他類別與環境變數不變；Flow、FFmpeg、libass 都不依賴 `LC_CTYPE`（Swift 解析數字與 locale 無關，FFmpeg 的 `av_strtod` 讀 `LC_NUMERIC`，libass 收 UTF-8 事件、不以 iconv 轉碼，字型經 Core Text）。不裝 signal handler（`Py_InitializeEx(0)`）；載入 VSScript 前忽略 SIGPIPE（同 mpv）：plugin 寫入沒有 `SO_NOSIGPIPE` 的 socket，如 SVP 的 svpflow2 在 SVP Manager 斷線後仍回報統計，否則 Flow 會結束。載入 Python、`libvapoursynth`、`libzimg`，皆連結系統的 libc++，沒有 libomp。VS 的執行緒每核一個（M4 Max 16 個），QoS 為 default，低於 Flow 的解碼執行緒；frame cache 上限由預設的記憶體四分之一改為 1 GiB。
- **節點類型**：`vapoursynth.script`（「VapourSynth Script」）只有參數 `script`（`.file(extensions: ["vpy"])`，已匯入腳本的名稱）。腳本另可讀 mpv 的 `container_fps`（輸入的幀率，VFR 為 0），寫給 mpv 的腳本不必修改。`make` 讀入原始碼，產生一個 `.frame` 的節點，到清單改變前沿用；未選或已移除的腳本拋錯。
- **腳本**：匯入的 `.vpy` 以原檔名複製到模組的 `ModuleContext.storage`，同名時取代；設定頁面編輯後一次寫入整個檔案（atomic）。兩者都不重建已建立的節點：`FramePlan` 只比較節點的 descriptor 與參數，播放中的段沿用讀入的原始碼，到清單改變或開啟其他影片時才讀入新的。名稱清單保留在記憶體，供節點類型列出而不讀磁碟：找到 VS 時在背景讀一次，設定頁面顯示、匯入與移除時更新，有變動時以 `nodeFilesChanged` 更新 `render.node-types`。「處理」頁面經模組註冊的 `NodeFileImporter`（`vapoursynth.script` 的 `script`）匯入（見 [Module UI](#module-ui)）。
- **Runtime**：`VSRuntime` 只實作 `FrameRuntime`。節點實作公開的 `VapourSynthFilterNode`（`script` 為 `VapourSynthScript`：原始碼、名稱與參數，`runtime` 預設為 `VSRuntime.runtimeID`），其他模組可依賴 `FlowVapourSynth` 提供自己的 VS 節點；VS 的 core、節點與 C 函式庫不公開。連續的 `VapourSynthFilterNode` 組成一個 VS 圖，依序在同一個 VSScript 環境求值，每個腳本的 `video_in` 為前一個的輸出 0；第一個的 `video_in` 為自訂來源 filter，注入上游 `FrameSource`。每個 generation 一個 VS 圖：`reset` 時捨棄，下一次 `next()` 在背景重新求值（重建 core 約 2 ms；`makeSegment` 求值、尚未取幀的圖留給第一個 generation，載入只求值一次）；求值在行程共用的一個序列 queue 執行、無法中止，`next()` 被取消（逾時 bypass、seek）時立即返回：執行中的求值完成後釋放該圖，尚在排隊的略過，連續 seek 不會累積求值。重建後輸出規格不同即為錯誤。
- **幀編號**：VS 為隨機存取模型，由段內轉換：`n` 為本 generation 起算的輸入序號，來源 filter 回報 2^24 幀。`getFrame(n)` 在 VS 的執行緒上等段的 `next()` 向上游拉到第 n 幀；段的 `next()` 以 `getFrameAsync` 預先要求 4 幀，在 callback 中喚醒。輸入窗保留最近的輸入幀，更早的請求為錯誤；每幀一份記憶體（4K 10-bit 約 25 MB），故窗由預先要求的 4 幀起，隨請求增大到至多 16 幀、不縮小：拉入的輸入超出已要求的輸出 k 幀（時間濾鏡讀之後的幀）時至少 4 + 2k 幀，同一幀再被要求時至少涵蓋它到最新一幀再加 4 幀。重定時的段輸入與輸出的序號不對應，一律 16 幀。較早的幀第一次被再次要求時已移出窗的腳本（如以 `BlankClip` 補起點、延遲 4 幀以上的 `video_in`）因此 bypass。預先要求、時間濾鏡與抽幀使輸入領先輸出，故 `SegmentRequirements.heldInputFrames` 為上限 16（輸入已複製進 `VSFrame`，解碼器的 surface 上限隨之提高、實際持有不變）。依片長配置的 filter（VDecimate）因回報的幀數可能用掉大量記憶體。
- **時間**：輸出 clip 的 fps 與輸入相同時沿用第 n 個輸入幀的時間；不同時為重定時的段，`spec.frameRate` 為該 fps，時間自 generation 的第一幀起依 fps 推算，輸入結束後只輸出時間在結束之前的幀。fps 為 0（VFR）時 `makeSegment` 拋錯。
- **排列**：輸入接受三平面與雙平面的 8／10-bit Y'CbCr（4:2:0、4:2:2、4:4:4），逐列複製進 `VSFrame`（雙平面拆開 CbCr）；輸出為三平面 Y'CbCr（`yuv420p`、`yuv420p10` 等）或 GBR（`gbrp`、`gbrp10`、`gbrp12`；VS 的 R、G、B 平面依序寫入 G、B、R，標為 identity matrix 與 full range），其他格式在腳本末端以 `resize` 轉換：RGB 的 9–10-bit 整數為 `gbrp10`，更高與浮點為 `gbrp12`；其餘為同取樣的 Y'CbCr（灰階為 4:2:0），8-bit 整數以外為 10-bit。再複製進段自己的 IOSurface pool。VS 不能匯入外部記憶體，每個邊界複製 2 次，計入該段耗時，連續的 VS 節點應排在一起。
- **成本**（M4 Max、release，`VapourSynthMeasurementTests`）：只輸出 `video_in` 的腳本每幀約 1 ms（1080p 8-bit）、1–5 ms（4K 10-bit，依 VS 預先處理的進度），即兩次複製。Seek 重建 VS 圖約 2 ms，故不沿用：keyframe seek 與沒有節點時相同（約 17 ms）；exact seek 時關鍵幀到落點的幀都經過腳本，沿用也省不下，1080p 加 `BoxBlur` 使中位數由約 100 ms 增為 310 ms。記憶體：輸入窗與預先要求的輸出各為一份 VS 的幀；只輸出 `video_in` 時播放中 4K 10-bit 約 +270 MB（窗固定 16 幀時 +560 MB）、1080p 約 +45 MB，時間濾鏡 `AverageFrames`（前後各 2 幀）4K 約 +940 MB（16 幀時 +1100 MB），多為 VS 的 frame cache；停止後部分留在行程內，再次播放不再增加。
- **錯誤**：Python 例外（附 traceback）、沒有 `set_output()`、不支援的輸入或輸出、fps 為 0（VFR）皆為 `VapourSynthError`；VS 的訊息轉到 Flow 的 log。求值失敗或載入、重建時的求值超過 `frameGraphFirstFrameTimeout` 時略過該項目，取幀失敗或逾時時 bypass 該段（見 [Frame Graph](rendering.md#frame-graph)），原因（含 traceback）列於 `PlayerStatistics.nodes`、統計 OSD 與「處理」頁面的該列，到清單改變或換片前不再重試。進行中的 `getFrame` 無法中止，bypass 的段的 VS 圖在請求返回後才釋放。
- **設定頁面**：顯示找到的版本、Python 與函式庫，或原因與 `brew install vapoursynth`；`vapoursynth.path` 欄位按 Return 或離開時經 `saveSetting` 寫入 `settings.json`（見 [Module UI](#module-ui)）；腳本清單可匯入（開檔）、編輯（sheet 中的等寬文字編輯器，⌘S 儲存；失敗時保留文字並說明原因）與移除（先確認）；找到 VS 時另有 plugin 清單（唯讀）：按「List Plugins」才在背景載入 VS（同上方的載入，之後留在行程內）並建立一個 core，列出它載入的 plugin（名稱、`core.<namespace>`、識別碼、版本與檔案，內建的沒有檔案），並註明自動載入的資料夾（函式庫旁的 `plugins`）；不安裝也不移除 plugin，`vapoursynth.path` 改變時清空。

### SVP

`FlowSVP` 讓 SVP Manager 以 mpv 的 JSON IPC 控制播放器的補幀：讀影片的屬性，選好設定檔後以 `vf add @svp:vapoursynth=<腳本>:4:25` 加入它產生的 VapourSynth 腳本。Flow 提供同樣的 socket，SVP 把 Flow 當成 mpv（log 為 `mpv [Flow.app, native]`），設定檔、倍率與開關都在 SVP Manager 中操作，Flow 沒有對應的設定。

- **啟用**：啟用時檢查一次 `~/Library/Application Support/SVP4/`，存在且行程是 App 才註冊設定頁面並觀察 `render.node-types`，否則什麼都不註冊：測試與 benchmark 不開 socket，否則會搶走 SVP，且它們在 SVP 交握中結束會使 SVP Manager 崩潰（SVP 4.7.2 實測）。SVP 晚於 Flow 安裝時，重新啟動 Flow 後生效。出現 `vapoursynth.script`（`FlowVapourSynth` 找到 VS 時與 `VSRuntime` 一併註冊）時註冊節點類型 `vapoursynth.svp` 並開 socket；消失（`FlowVapourSynth` 停用）時關閉 socket、移除 SVP 的項目並撤銷類型。可在「模組」頁面單獨停用。
- **Socket**：SVP Manager 只輪詢設定 `main.setup.mpv` 的路徑（預設 `/tmp/mpvsocket`、`/tmp/iinasocket`），不掃描目錄，故 Flow 依序使用其中第一個沒有程式在聽的路徑（IINA、mpv 用著的不動，崩潰留下的檔案取代），都被佔用時不開，設定頁面列出原因。檔案為 0600，只接受同一使用者的連線（`getpeereid`）；結束時只刪除自己建立的檔案。讀寫在一個背景 queue，client 以 fd 識別；請求依序交給 main actor 經 `PlayerAPI` 處理，每個請求至多讀一次統計。
- **協定**：只實作 SVP 用到的部分（錄自 SVP 4.7.2 與 mpv 0.42 之間的流量，並對照其執行檔）。`get_property`：`path`、`mpv-version`（回報 `mpv v0.41.0`，SVP 需 0.38 以上）、`input-ipc-server`、`working-directory`、`vf`、`video-params`（SVP 讀的 `w`、`h`、`par`、`pixelformat` 與色彩）、`video-codec`、`container-fps`、`estimated-vf-fps`（Frame Graph 最後一段的輸出幀率，SVP 每秒讀一次）、`estimated-frame-number`、`video-frame-info`（一律逐行）、`duration`、`pause`、`user-data`、`display-names`（主視窗所在螢幕，`名稱 (序號)` 同 mpv）；`observe_property`（`path`、`display-names` 改變時送出）、`set_property pause`、`request_log_messages`（不送 log）；事件只送 SVP 處理的 `seek`、`playback-restart`。換片時 SVP 斷線後重連、讀 `vf`、移除舊濾鏡再加入新的；閒置時也保持連線。
- **濾鏡**：`vf add` 只接受一個 `vapoursynth` 濾鏡，腳本須直接在 SVP 的 `scripts/` 中；成為 `render.frame-nodes` 最後一項 `{"type": "vapoursynth.svp", "script": "<檔名>"}`。同 mpv 的 `vf`，以 `PlayerAPI.set` 寫入，屬執行期調整、不寫入 `settings.json`（「處理」頁面的清單不顯示，流程與統計照常列出）；`settings.json` 改變而換掉清單時再補回，`vf remove`／`clr` 時移除。最後一個連線斷開 5 秒內沒有重連（SVP 已結束）也移除，以免它的腳本套用到之後的影片。
- **節點類型**：`vapoursynth.svp`（「SVP」）的 `isAddable` 為 `false`，「處理」頁面的加入選單不列出：socket 會把清單中該類型的項目都換成 SVP 選的那一個（未選時移除）。參數 `script` 為檔名，`make` 從 SVP 的 `scripts/` 讀入；只接受本次啟動中 SVP 加入過的檔名，`settings.json`、MCP 與 CLI 寫入的項目不能指定 SVP 沒選的腳本。腳本由 SVP 依影片產生（`container_fps`、8／10-bit），與 `vapoursynth.script` 同在 `VSRuntime` 執行，SVP 的 plugin（`libsvpflow1/2.dylib`，含 arm64）由腳本自 `/Applications/SVP 4 Mac.app` 載入。
- **錯誤**：`vf add` 的檔案不在 `scripts/` 或不存在時回 `error running command`；段被略過或 bypass 的原因同其他節點，列於「處理」頁面與統計 OSD。
- **設定頁面**：顯示 socket 的路徑、都被佔用的原因，或沒有 `vapoursynth.script` 時需要 VapourSynth 與其模組。
- **成本**：只在裝有 SVP 且有 VS 時建立 socket 與一個背景 queue，不輪詢；client 通常只有 SVP 一個，以陣列而非字典保存（少一組泛型特化），模組約 83 KB（release、arm64）。
