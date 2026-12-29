# Changelog

## [Unreleased]

### Added

### Improvement

- 設定視窗「模組」頁面：已安裝的模組與社群模組合併為一個清單，最上方可搜尋、篩選（已安裝、未安裝、隱藏內建模組，預設隱藏）與加入模組（選擇檔案、從 GitHub 安裝）；GitHub repository 的連結改在版本旁，不再列出授權

### Fixed

## [0.2.0] - 2026-12-29

### Added

- 簡體中文、日文、韓文、德文、法文與西班牙文介面，依系統的偏好語言選擇
- 影片幀率與螢幕刷新率相符時（如 23.976p 或 SVP 補到 119.88 fps 於 120 Hz 螢幕、23.976p 以 3:2 於 60 Hz 螢幕），改依螢幕的刷新播放，不再每隔數秒到數十秒重複一幀；音訊速度隨之調整至多 1%。`video.sync` 設為 `audio` 可改回以音訊為準
- 統計 OSD 與 MCP `statistics` 列出同步模式、每幀 vsync 數與速度修正；設定視窗「影像」頁面可切換同步方式
- 歡迎視窗：未開啟影片時顯示 `Open…` 與最近播放的檔案；點最近一個或按 Return 續播，其餘依日期分段並附剩餘時間，可從最近播放移除或清除全部；從 Finder 或 `flow` 開檔啟動時不出現
- 拖放檔案到播放視窗時顯示放開即播放的提示
- 在影片上按右鍵播放、暫停（控制列與控制面板上不會）
- 開啟 ADTS 格式的 AAC 音訊檔（`.aac`），有時長與可拖動的進度列；時長依開頭的位元率估算，VBR 檔可能與實際略有出入
- 播放 RGB 編碼的影片：H.264（High 4:4:4 Predictive）、HEVC、VP9（Profile 1、3）與 AV1，8-bit 與 10-bit，以軟體解碼（HEVC 在有 4:4:4 硬體解碼器的晶片上以硬體解碼）
- 播放 12-bit 的 HEVC、VP9 與 AV1，以軟體解碼；沒有對應硬體解碼器時，10-bit 單色的 HEVC 與 AV1 改以軟體解碼
- 播放 MPEG-TS 中以 LATM 封裝的 AAC 音訊（stream type 0x11，部分 DVB、ISDB-Tb 廣播），原本只有畫面
- `set <property> <值>` Command（同 mpv）：在 `input.conf`、`flow -c` 與 MCP `command` 以文字設定 Property，如 `set sub.track no` 關閉字幕；指令的參數可加引號，含空白或以 `#` 開頭（見 `docs/architecture/player-api.md#按鍵綁定`）
- 播放 `http`、`https` 網址的影片與音訊：以 `flow <網址>`、`flow://open` 連結或 MCP `load` 開啟，可拖動進度列；連線中斷時自動重新連線，網路太慢時停在原處等資料、不會結束；開不了時提示伺服器的回應或連線錯誤（如找不到伺服器、HTTP 404）
- 播放 HLS 串流（`.m3u8`）：`http`、`https` 網址或本機的 playlist，segment 為 MPEG-TS 或 fMP4；有多個畫質時播放頻寬最高者，可拖動進度列。直播沒有時長、無法改變播放位置，直播結束時播完；segment 開不了時提示伺服器的回應。尚不支援加密的 HLS，也不顯示其 WebVTT 字幕
- 播放 SMB（`smb://`）網址的影片與音訊，不必先在 Finder 連線：網址可含使用者與密碼（如 `smb://user:pass@nas.local/共用資料夾/影片.mkv`，沒有時以訪客登入）；可拖動進度列，連線中斷或伺服器沒有回應時自動重新連線；帳號或密碼錯誤、找不到檔案或共用資料夾時提示原因
- 播放 WebDAV（`dav://`、`davs://`）網址的影片與音訊，同 `http`、`https`；網址可含使用者與密碼（如 `davs://user:pass@nas.local/movies/影片.mkv`），`http`、`https` 網址亦同；帳號或密碼錯誤時提示伺服器的回應（HTTP 401）
- `File › Open URL…`（⇧⌘O）與歡迎視窗的 `Open URL…` 按鈕：輸入網址播放；也可把網頁上的影片連結拖到視窗
- 音訊直通（實驗性，尚未在擴大機上驗證）：在 `settings.json` 設 `audio.passthrough` 為 `true` 後，若系統輸出裝置（如 HDMI）支援，AC-3、E-AC-3、DTS、TrueHD 不解碼，獨佔該裝置原樣送到擴大機或電視；暫停與結束時還原裝置
- 設定視窗的 VapourSynth 頁面可直接編輯已匯入的腳本（⌘S 儲存）；播放中的影片到節點清單改變或開啟其他影片時才套用
- 設定視窗的 VapourSynth 頁面可列出 VapourSynth 載入的 plugin（名稱、版本與檔案）；按下「List Plugins」時才載入 VapourSynth
- 使用者 shader 支援 `//!BUFFER`（uniform block 與 `//!STORAGE` 的 storage block）與 `//!STORAGE` 的 `//!TEXTURE`，與 mpv 的輸出一致：storage 的內容跨 pass 與幀保留（如逐幀累積的統計），到重新加入 shader 或 `CONSTANT`／`DEFINE` 參數改變時重設；`.metal` 也可使用 `//!TEXTURE`（`.metal` 的 `//!BUFFER` 尚不支援，含它的 shader 略過）
- Community Modules：設定視窗「模組」頁面列出經審查的社群模組，經確認後安裝；每個模組釘住一個版本，檔案與清單的 SHA-256 不符時不安裝，「檢查更新」依清單更新從這裡安裝的模組。官網的 [Community Modules](https://flow.lanstar.dev/modules) 列出同一份清單；模組作者以 PR 加入 `community/modules.json`，以 `flow-module catalog lint` 檢查
- 在設定視窗「模組」頁面安裝、更新與解除安裝第三方模組：選擇或拖放 `.flowmodule`、輸入 GitHub 網址（repository、release 或模組的資料夾），安裝前確認版本、來源與需要的能力，並提醒模組以 Flow 的權限執行；在 Finder 開啟 `.flowmodule` 或執行 `flow-module install` 也會進入確認
- 第三方模組可經 `flow_module.h` 或 Swift 的 `FlowModuleSDK`（模組 SDK 0.3.0）註冊 Display Graph 節點：以 bundle 的 `Contents/Resources/` 中自帶的 metallib 在 Flow 的 Metal 4 runtime 上執行，可讀取 Property；一個節點可有多次 dispatch，其間的中間紋理由 Flow 依畫面尺寸配置，並與其他時候使用的紋理共用記憶體；輸出與中間紋理可為單、雙或四通道（`TextureFormat`），處理 luma 平面的節點以 `r16Float` 輸出，4K 為 17 MB 而非 66 MB；`configure` 可從 `context.nativeSize` 取得 `NATIVE` 的尺寸，不必綁定 `NATIVE` 而多一個合併平面的 pass；SDK 附 Flow 的 shader 標頭與把 target 的 `Shaders/` 編成 metallib 的 plugin `FlowMetalLibrary`（`flow-module build` 把編好的 metallib 放進 `.flowmodule`，`verify` 檢查它），`FlowModuleSDKTesting` 可在 GPU 上跑節點測試（可指定輸出紋理、uniforms 與輸入的位元深度或格式）、以 `gpuTimes` 量每幀的 GPU 時間，並檢查節點每幀的 `encode` 不配置記憶體
- 第三方模組使 Flow 崩潰時，下次啟動提示：載入中崩潰的模組已停用；執行中崩潰的可選擇停用；啟動後不久連續崩潰時可改以安全模式重新啟動（或啟動時按住 ⇧）
- `flow-module --version` 列出 ABI、`init` 所用的 Swift 與 Rust SDK 版本與支援的 capability；`verify` 回報缺少的 capability 時一併列出此版支援的，拼字相近者提示正確的名稱（如 `media.sources` → `media.source`）
- `flow-module test`：以 Flow 的載入器檢查任何模組（載入與啟用、Flow 不因 capability、id 前綴或重複而拒絕註冊、停用後再啟用註冊相同的元件、`retire` 後 `FlowModule.destroy` 執行且無殘留的 `FlowRef`、節點與 sampler 的 `prepare` 不失敗（含節點類型每種選項的節點，以及 `configure` 失敗而略過的），輸出的尺寸與格式不致使 Flow 略過節點、`requires`），並經 Flow 的 adapter 跑各節點一幀：開啟 Metal 的 validation 時沒有錯誤、輸出已寫滿，`encode` 不配置記憶體（不計 Metal 在 encoder 第一次 barrier 的配置）；每項在各自的行程中同時執行，模組 crash 或卡住只使該項失敗，`activate` 失敗時略過之後需要啟用的項目。`--spec` 改對實作 `SDK/conformance/SPEC.md` 的模組跑各元件的註冊與呼叫、`REVOKED`、`INCOMPATIBLE`、id 前綴與節點的 GPU pass，供各語言 SDK 的作者檢查 SDK。它執行的 `flow-module-conformance` 隨 `flow-module` 安裝，情境內建於其中
- `flow-module init --lang swift|c|rust|cpp` 建立 Swift、C、Rust（Cargo）或 C++（CMake）的模組專案並印出下一步（建置、單元測試、`flow-module test`），`--sdk <Flow 的 checkout>` 改用 checkout 中的 SDK；C 範本以 Swift 的 `TestHost()` 測試並預接 `FlowMetalLibrary`，C++ 範本的測試附完整的假 Flow（記錄註冊、逾時 30 秒），CMake 專案連結 SDK 的 `FlowModule::ABI`。`--c` 改為 `--lang c` 的別名並在下一版移除；`flow-module build` 依 `Package.swift`、`Cargo.toml` 或 `CMakeLists.txt` 以對應的工具建置，Cargo 與 CMake 專案根目錄的 `Shaders/*.metal` 以 Flow 的 shader 標頭編成 metallib 放進 `.flowmodule`
- Swift 模組 SDK：`uses` 預設為全部 capability，`host.componentID(_:)` 組元件 id，`host.makeShaderLibrary(device:)` 載入 bundle 的 metallib，`Metal4ComputeKernel` 取代節點自寫的 pipeline 快取，可依紋理的尺寸或指定的執行緒數 dispatch，`pass.storeUniform(_:at:)` 檢查範圍；`FlowModuleSDKTesting` 的 `TestHost(MyModule.self)` 從 `flowmodule.json` 取模組 id，可依名稱取元件、依 scheme `open` 網址，節點以 `render(TestImage)` 一步跑完並檢查輸出已寫滿。範本預接 `FlowMetalLibrary`
- Rust 模組 SDK（crate `flow-module-sdk` 0.1.0，與原始綁定 `flow-module-sdk-sys`）：以 trait 實作 media source、demuxer、影像、音訊、字幕 decoder 與 Display Graph 節點（Metal 物件為 `objc2-metal` 的型別，節點所需的 `objc2-metal`、`objc2-foundation` 由 crate re-export），`flow_module!` 匯出入口；callback 中的 panic 讓該呼叫失敗而不越過邊界。Flow 傳給 demuxer 與 decoder 的 source、opener、`FrameSink` 在其釋放後失敗（`REVOKED`）或不做事，`PcmSink` 只借給 `decode` 與 `drain`，不必 `unsafe` 即可安全使用。`flow-module init --lang rust` 的專案改用它
- `flow-module verify`、`test`、`install` 不給檔案時取專案以 `build` 打包的 `.flowmodule`，`build` 刪除同一模組其他版本的；錯誤只印該指令的用法，`flow-module help <指令>` 印出指令的選項；`build` 在建置前檢查 manifest 的 `abi` 與 `requires`，Cargo 專案的版本須與 manifest 相同
- Rust 模組 SDK：`USES` 預設為全部 capability，`host.component_id`、`host.make_shader_library`、`Metal4ComputeKernel`、`pass.store_uniform` 同 Swift SDK；feature `testing` 的 `TestHost::new::<MyModule>()` 從 `flowmodule.json` 取模組 id，同 Flow 檢查註冊並驅動各元件，範本的測試改放 `tests/` 並使用它；`Metal4NodeObject` 保存節點自己的 residency set、buffer 與 texture，不必寫 `unsafe`；`NodeContext::new` 供測試呼叫 `configure`；re-export 的 `objc2-metal` 開啟 barrier 所需的 feature
- 第三方模組的 Display Graph 節點可在 `configure` 回傳此次畫面組成的狀態（`NodeTextures.state`，capability `display.node.state`，C 為 `FlowNodeTextures.state` 與 `state_release`），`encode` 從 `pass.state` 讀取：舊的組成在 GPU 用完前讀到的一律是自己的值，不必以 atomic 存在節點上；Property 改變時以新的狀態重畫
- 第三方模組可登記自己的 Property（capability `vocabulary.property`；Swift 與 Rust SDK 為 `PropertyDescriptor`，C 為 `register_property` 的 JSON）：bool、int、double（可設範圍）、string 或 choice，名稱以模組 id 開頭，可保存在 `settings.json`、經 MCP 與 `input.conf` 設定，節點以 `properties` 讀取，如節點的開關與強度；模組停用時撤銷。`FlowModuleSDKTesting` 與 Rust 的 `TestHost` 同 Flow 檢查並列出登記的 Property
- 第三方模組可註冊節點類型（capability `node.type`；Swift 與 Rust SDK 為 `NodeType`，C 為 `register_node_type` 與 `FlowNodeType`）：`render.display-nodes` 的每一項各帶參數（數值、布林或選項），模組的 `make` 在背景依參數建立節點，參數改變時可由 `update` 沿用而不重建。`FlowModuleSDKTesting` 與 Rust 的 `TestHost` 同 Flow 檢查參數並在另一個執行緒 `make`，`flow-module test` 加入建立、沿用與繪製的情境
- 第三方模組可註冊 sampler（capability `display.sampler.metal4`；Swift 與 Rust SDK 為 `Metal4SamplerNode`，C 為 descriptor 的 `isSampler` 與 `FlowMetal4Sampler`）：模組只提供 metallib 中的 `[[visible]]` 函式（可以 function constant 特化），Flow 把它連入自己的 pass，在 `scale` 作為縮放器、在其他 hook 逐像素取樣，其後的步驟同一個 pass 完成，不另寫出、讀回紋理；節點類型的項目也可交出 sampler。`FlowModuleSDKTesting` 把函式連入測試 kernel 在 GPU 上執行，`flow-module test` 的繪製與 `encode` 情境涵蓋 sampler
- 第三方模組可註冊 Frame Graph（預先處理）的節點類型（capability `frame.node`、`frame.node.metal4`；Swift SDK 為 `graph` 為 `.frame` 的 `NodeType` 與 `Metal4FilterNode`，Rust 為 `NodeGraph::Frame` 與 `EntryNode::filter`，C 為 `FLOW_NODE_GRAPH_FRAME` 與 `FlowNodeSink.add_frame_node`）：`render.frame-nodes` 的項目以模組的 Metal 4 節點處理每一幀，與 Flow 內建的節點同在一段，零拷貝讀寫 IOSurface，commit 與等待 GPU 由 Flow 負責。`FlowModuleSDKTesting` 的 `TestFilterNode` 在 GPU 上跑一幀，`flow-module test` 以 Flow 的段執行 Frame Graph 的節點
- 設定視窗「處理」頁面的「後處理」清單：不必手改 `settings.json` 即可加入模組提供的節點（如 Anime4K、ArtCNN），調整參數、開關、拖曳排序與移除，與使用者 shader 排在同一份清單，同一種可加入多次；播放時顯示 GPU 每幀耗時與沒有作用的原因。原「使用者 shader」區段併入此清單：匯入的檔案在清單下方展開，可再次加入或刪除；從清單移除 shader 不再刪除檔案

### Improvement

- `flow-module init` 建立的 Swift 模組以 `moduleAliases` 依模組 id 為 SDK 改名：同時載入多個 Swift 模組時不再出現「Class … is implemented in both」的警告，10 個模組的啟用由約 17 ms 縮短為 7 ms。`flow-module build` 遇到未改名的 Swift 模組時警告，並印出要補的設定
- `flow-module` 每次呼叫 `ditto`、`codesign`、`swift`、`cargo` 等工具後不再多等約 65 ms：`verify` 約快 4 倍、`pack` 約快 3 倍，Cargo 專案未變更時的 `build` 約快 2.5 倍；`checksum` 大檔時的記憶體用量降為約二十分之一
- `flow-module build` 把專案根目錄的 `LICENSE`（或 `LICENSE.txt`、`LICENSE.md`）放進 `.flowmodule`，使每份副本都附上授權聲明；`verify` 在模組沒有它時警告，列入 Community Modules 則必須有
- `flow-module build` 去掉模組 dylib 的 local symbol，Swift 模組約小一半，並把符號留在 `.build/flow-module/<id>-<version>.dSYM`，供查出 crash report 中的函式（見 `docs/module-sdk.md#建置與打包`）
- `flow_module.h` 的 `FLOW_STR` 改為可直接作引數的運算式（C 不再需要 `(FlowStr)` 轉型，原寫法無法編譯）；說明改以 C 的語意撰寫，開頭附註冊的範例
- 模組的字幕 capability 改名為 `subtitle.decoder`（`FLOW_CAP_SUBTITLE_DECODER`、Swift `.subtitleDecoder`、Rust `Capability::SUBTITLE_DECODER`）；Flow 拒絕註冊時說明修法（缺的是 Flow 還是模組的 `uses`、id 須以哪個前綴開頭、vtable 的 `size` 未設），錯誤代碼以名稱顯示，如 `(incompatible)`
- MCP `status` 的 `modules.list` 列出第三方模組的版本（`version`）、來源（`source`）與偏好順序（`placement`）
- 從 GitHub 安裝模組時顯示下載進度（已下載與總大小）；伺服器未提供大小時只顯示已下載的大小
- 第三方模組的元件與節點 id 須以模組 id 加 `.` 開頭（如 `com.example.hello.source`），否則註冊失敗，避免與其他模組撞名；模組以 `FlowHost.module_id`（SDK 的 `ModuleHost.moduleID`）取得自己的 id，`FlowModuleSDKTesting` 的 `TestHost` 同樣檢查
- 使用者 shader 改列在 `render.display-nodes`（每項為 `{"type": "user-shader.<檔名>", "bypass": false, …參數}`）：每個 shader 有自己的參數，同名參數不再共用，同一 shader 可以不同參數加入多次；統計與 MCP `statistics` 的 `entry` 指 `render.display-nodes` 中的位置，節點的 `userShader` 欄位已移除（改以 `type` 辨識）。`settings.json` 的 `render.user-shaders`、`render.user-shader-opts` 在啟動時自動改寫為 `render.display-nodes`；這兩個 Property 已移除，經 MCP 寫入它們會失敗
- 第三方模組節點的 `bindings` 先找同一模組以 `savedTexture` 存下的紋理，找不到才找其他節點存下者，名稱不必再加模組 id 前綴
- ProRes 改用 VideoToolbox 原生的 16-bit 輸出，解碼少一次轉換；ProRes 4444 保留 12-bit，不再降為 10-bit
- 有 AV1 硬體解碼器的晶片（M3 起）改以硬體解碼 AV1（Main），1080p 的 CPU 用量約為軟體解碼的三分之一；硬體解碼失敗時改以軟體解碼繼續播放。這些晶片也可播放 10-bit 單色 AV1
- MCP `command` tool 的說明列出各 Command 的用法與說明；設定視窗編輯快捷鍵時，參數不符會列出該 Command 的用法
- 開檔與 seek 時首幀更快上屏：起播前以螢幕的最高刷新率繪製，ProMotion 螢幕上約快 10 ms
- 啟動後開啟的第一個檔案，首幀再快約 15 ms
- 不支援 range 請求的伺服器上的影片無法改變播放位置：進度列、seek 快捷鍵與系統的跳轉控制停用，`seek` 回 `notSeekable` 錯誤、播放不中斷，不再每次 seek 都從頭下載；唯讀的 `playback.seekable` Property 標示能否 seek
- Frame Graph 的節點（如 SVP 補幀、VapourSynth 腳本）改為預先處理約 0.5 秒的畫面（原為 5 幀；4K 至多約 10 幀、256 MiB），吸收處理時間的起伏，減少掉幀
- 設定視窗側邊欄的圖示改為單色的符號，不再是各頁不同顏色的方塊；頁面重新分為「播放器」「影音」「控制」「擴充功能」四組並加上標題
- VapourSynth 腳本輸出 RGB 時改以 G、B、R 平面直接顯示（8、10、12-bit），不再轉為 Y'CbCr；浮點 RGB 轉為 12-bit
- SVP 改為獨立的模組，可在設定視窗「模組」頁面單獨停用而保留 VapourSynth 腳本；SVP Manager 的 socket 改列在自己的「SVP」頁面
- MCP 讀取的 `render.node-types` 列出每個節點類型所屬的模組（`module`）
- 設定視窗「處理」頁面的節點列以勾選框開關節點（原為「旁通」勾選框，寫入的 `bypass` 不變），「+」選單改依模組分組；清單中的類型不再由任何模組提供時說明原因，仍可移除
- 統計 OSD 不再列出以 `bypass` 關閉的 Display 節點，以及正常執行的節點所略過的步驟（如放大倍率用不到的）
- MCP `statistics` 的節點列出 `savesTexture`（只存下供其他節點讀取的紋理）；以 `bypass` 關閉的 Display 項目，`skippedReason` 一律為 `bypassed`
- 因太慢而被旁通的後處理節點會自動再試：Mac 過熱或忙碌使 GPU 一時變慢時，不必改設定或重新開檔。先隔 30 秒播放時間，每失敗一次間隔加倍，至多 8 分鐘；改變節點的設定或換片時立即再試。該列、統計 OSD 與 MCP `statistics` 的原因標示為暫時
- 設定視窗「處理」頁面展開節點時，參數對齊節點的名稱

### Fixed

- `settings.json` 或 `input.conf` 不是有效的 UTF-8 時（如以 Latin-1 存檔的註解），在設定視窗改設定會把其中的字元永久改成 `�`；改為提示並保留檔案原樣，存成 UTF-8 後才套用
- 部分 MP4 的幀率改用標稱值（如 24000/1001），原用時間戳的平均（如 1532115000/63901963），使 SVP 補幀失敗（`SVSmoothFps: 'scene.mode' value isn't supported`）或輸出幀率超出範圍而略過
- MP4、MOV 與 MPEG-TS 中 soft telecine（以 3:2 pulldown 旗標從 23.976p 播成 29.97 fps）的 H.264 與 MPEG-2 影片，在 60 Hz 與 120 Hz 螢幕上每幀都依 3:2 顯示：原在 120 Hz 螢幕上以 24 Hz 刷新，MPEG-TS 的幀率還誤判為約 19.98 fps 而以 20 Hz 刷新，部分幀不落在刷新上
- 設定視窗「音訊」頁面不再列出「音訊直通」：v0.1.0 開啟它沒有作用，直通尚未在擴大機上驗證；`audio.passthrough` 仍可在 `settings.json` 設定
- RGB 編碼的 HEVC（4:4:4、matrix identity）在有 HEVC 4:4:4 硬體解碼器的晶片（如 M4 Max）上色彩錯誤，原被當成 Y'CbCr 以 BT.709 轉換；改為直接以 G、B、R 顯示
- 一個 PES 含多個 AAC 幀的 MPEG-TS 檔（如新版 FFmpeg 的輸出），PES 第一個以外的音訊幀沒有時間；改依幀長接續計時
- MPEG-1 影片未標示色度位置時改依規格置中（原為靠左），色彩邊緣不再偏移半個色度樣本
- H.264 影片標示色度位置為 top left 時改依標示（原當成置中），色彩邊緣不再上下偏移半個色度樣本
- 可變刷新率螢幕上以非 1× 速度播放時，刷新率仍依原幀率而丟幀（如 24p 以 1.25 倍速在 ProMotion 螢幕每 5 幀丟 1 幀）；改依實際播放的幀率
- 視窗被遮住或移到其他桌面（Space）時，統計 OSD 與 MCP `statistics` 的丟棄幀每秒增加數十幀，實際並未少顯示任何幀；這些幀改計入 MCP `statistics` 的 `framesHidden`
- 播放中 seek 時，控制中心等系統的「正在播放」短暫顯示為暫停；改為維持播放，也減少 seek 後數秒內的延遲幀
- 開檔或 seek 時若渲染落後，會跳過起點或 seek 目標的那一幀，現在一律先顯示它
- MCP `command` tool 可經 `cycle`、`add` 修改 `mcp.*`，讓 agent 關掉或移走自己連線的 server；改為與 `set` 一樣拒絕
- `flow -c` 的指令含換行時只執行第一行卻回報成功（如 `flow -c $'pause\nstop'`）；改為含換行等控制字元時回報引數錯誤（結束碼 64）
- `flow -c` 的指令超過 4096 bytes 時回報 `no reply from Flow`（結束碼 74）；改為引數錯誤（結束碼 64），其他經 socket 送來的過長指令收到 `error: command too long`
- MCP `command` tool 的說明漏列 `playlist-prev`、`playlist-next` 與模組登記的 Command；改由播放器的 Command 目錄產生
- 未開啟媒體時，`playlist-prev`、`playlist-next`（⌘←／⌘→、`flow -c`、MCP `command`）不做事卻回報成功；改為與 `play`、`pause` 一樣回 `notLoaded`
- Frame Graph 的第一個節點出錯而略過、或載入時無法建立時，下一個節點若不接受目前解碼器的輸出排列也一併略過；改為換用輸出其排列的解碼器，繼續套用該節點
- 以硬體解碼時，改用前後幀較多的 Frame Graph 節點會重建解碼器；VideoToolbox 自行管理緩衝，改為沿用
- 有 Frame Graph 時換用顯示模組，節點的輸出仍依原本的顯示端檢查；改為依新的顯示端重建
- 有程式連上 `flow -c` 的 socket 卻不送完指令時，之後的 `flow -c` 都要等它逾時，零星送出位元組可拖延更久；同時等待的 `flow -c` 超過 8 個時誤報 Flow 未開啟。改為各連線分開讀取，連線後 2 秒內未送完一行即關閉
- 以不同版本的 `flow_module.h` 建置的 Swift 模組同時載入時，加大的 struct 在泛型程式碼中可能取得另一個模組的 size 而越界讀寫：帶 `size` 的 struct 的 tag 改帶 layout 修訂號（如 `FlowHost_r1`），各有自己的 type metadata；已建置的模組照常載入。C 與 C++ 須以 typedef 名稱（`FlowHost`）引用 struct，不再能寫 `struct FlowHost`
- 開啟「減少動態效果」時，設定視窗「處理」頁面展開節點的參數不再有動畫
- 設定視窗「處理」頁面改動節點清單時，不再刪除 `settings.json` 清單內的註解、不再把其他項目的無效值改成預設值，也不再蓋掉其他編輯器剛存的內容；清單含無效的項目時不再顯示成空清單而在加入節點後遺失原有項目
- 設定視窗「處理」頁面的節點列可用鍵盤選取（空白鍵或 Return），按 Delete 移除

## [0.1.0] - 2026-12-03

### Added

- 模組作者的命令列工具 `flow-module`（`brew install xlanstar/tap/flow-module`）：建立 Swift 或 C 的模組 package，建置、打包並檢查 `.flowmodule`，以新的 Flow 載入試用（見 `docs/module-sdk.md`）
- 模組的 Swift SDK `FlowModuleSDK`（以 SwiftPM 引用 `github.com/xlanstar/flow-module-sdk`）：以 Swift 實作 media source、demuxer 與影像、音訊、字幕解碼器；`FlowModuleSDKTesting` 不需 Flow 即可測試模組（見 `docs/module-sdk.md`）
- 第三方模組（預覽）：以 `--module <目錄>` 啟動 Flow.app 時，載入經 C ABI（`flow_module.h`，ABI 0 可能變更）實作 media source、demuxer、影像、音訊或字幕解碼器的 `.flowmodule`；載入時使 Flow 崩潰的模組在下次啟動時加入 `modules.disabled`（見 `docs/cli.md`）
- SVP 補幀：裝有 SVP 4 Mac 與 VapourSynth 時，SVP Manager 會像接管 mpv、IINA 一樣接管 Flow，播放時依 SVP 的設定檔補幀（如 24 → 60 fps），換片時自動換用新的腳本；設定檔與開關都在 SVP Manager 中操作。Flow 使用 SVP 預設輪詢的 `/tmp/mpvsocket` 或 `/tmp/iinasocket` 中沒被其他播放器佔用的一個，見設定視窗的「VapourSynth」頁面
- VapourSynth 腳本可讀 mpv 的 `container_fps`（輸入的幀率），寫給 mpv 的腳本不必修改
- Display Graph 各節點的 GPU 耗時：設定視窗「處理」頁面的使用者 shader 列與「流程」、統計 OSD 與 MCP `statistics` 列出每幀耗時（與內建步驟同一 pass 的節點標示為合計），只在檢視時逐幀量測；某個節點的 pass，或使用者 shader 各 pass 的合計，連續多幀比一幀顯示的時間還久時旁通它（使用者 shader 整個旁通），播放不中斷，並在其列、流程與 OSD 顯示原因，到清單或參數改變時再試
- 設定視窗「處理」頁面的「使用者 shader」：以「匯入…」或拖放匯入 `.glsl`／`.metal`，勾選、拖曳排序與移除；每列以標籤顯示 `//!HOOK`，並列出編譯失敗、hook 未觸發等略過的原因；選取一列調整其 `//!PARAM`（同名參數由所有 shader 共用，沒有上下限的以數字欄位輸入），播放中或暫停時立即顯示在畫面上
- 設定視窗的「處理」頁面（預先處理在安裝 VapourSynth 時出現）：以清單加入、移除、排序、旁通 Frame Graph 的節點並調整參數，每列顯示每幀耗時、改變幀率時的輸出幀率，以及略過或旁通的原因（如腳本錯誤、逾時）；「流程」唯讀列出目前影片的 Frame Graph 各段與 Display Graph 各 hook 的節點、所在 pass 或略過原因
- 統計 OSD 與 MCP `statistics` 列出 Frame Graph 各段的輸出幀率與略過的節點、Display Graph 各節點的 hook 與所在 pass，以及 hook 未觸發等略過的使用者 shader 與原因
- 使用者 shader：mpv 格式的 `.glsl` 與依 Flow Shader ABI 的 `.metal` 放進 `~/Library/Application Support/dev.lanstar.flow/Modules/dev.lanstar.flow.user-shaders/`，以 `settings.json` 的 `render.user-shaders` 依序啟用（兩種可混排），`render.user-shader-opts` 設定 `//!PARAM`，`//!TEXTURE` 常數紋理（如 RAVU 的權重表）亦可使用，FSRCNNX、RAVU、Anime4K、ArtCNN、KrigBilateral、SSimSuperRes 與 mpv 的輸出一致；播放中改清單或參數立即生效，編譯失敗的 shader 略過、播放不中斷（見 `docs/architecture/modules.md#usershaders`）
- VapourSynth 腳本：在設定視窗「處理」頁面的預先處理加入「VapourSynth Script」節點並匯入 `.vpy` 腳本（「VapourSynth」頁面另可管理腳本），在顯示前處理影片，如去交錯、去除 3:2 pulldown、改變幀率；腳本出錯或逾時時略過該節點、播放不中斷。使用以 Homebrew 安裝的 VapourSynth（Cask 一併安裝，DMG 另執行 `brew install vapoursynth`），路徑可在頁面或 `vapoursynth.path` 指定
- 視窗可為任意大小，影片置中並補黑邊：放到最大即填滿螢幕，旋轉畫面時視窗不變；設定視窗「介面」頁面的「維持影片長寬比」（`window.keep-aspect`）可恢復鎖定比例
- 逐幀：`,`／`.` 暫停並顯示上一幀／下一幀（`frame-step -1`、`frame-step`，鍵位同 mpv）
- ⌘K 順時針旋轉畫面 90°（`cycle video.rotate`）
- ⌘←／⌘→ 開啟同資料夾中依檔名排序的上一個／下一個影音檔，並依播放紀錄續播（`playlist-prev`、`playlist-next`）
- MCP `command` tool：執行與 `flow -c`、快捷鍵相同的一行指令（如 `cycle video.rotate`）
- App 圖示
- HDR10 與 HLG 影片在支援 EDR 的螢幕上以 HDR 亮度顯示，由系統 tone mapping
- 雙擊影片進入、退出全螢幕
- 控制面板的「縮放」區段：選擇縮放器、縮放光域與銳化強度
- 控制面板可旋轉畫面：0°、90°、180°、270° 四個按鈕，設定視窗「影像」頁面的旋轉也改為同樣的按鈕
- HDR tone mapping 可選（`render.tonemap`）：`auto`（預設，系統）、`system` 或 `bt2390`（由 Flow 依螢幕當前的 EDR headroom 以 BT.2390 對應）；統計 OSD 與 MCP `statistics` 顯示實際的 tone mapping
- Dither（`render.dither`）：色彩調整、縮放器或 tone mapping 後寫入 8／10-bit 畫面時加 ordered dither，避免漸層色帶；`ordered` 亦套用於未處理的影片，`no` 關閉
- 控制列可拖曳到其他位置，結束 Flow 後保留；雙擊空白處回到預設位置
- MCP server：AI agent 可開檔、播放、暫停、seek（含相對 seek）、調整音量／速度／旋轉／全螢幕並讀取播放狀態（預設關閉，見 `docs/mcp.md`）
- 命令列工具 `flow`：從終端機開檔（`--start`、`--pause`、`--fullscreen`），或以 `-c` 對執行中的 Flow 執行 Command（如 `flow -c seek -10`）；Homebrew Cask 一併連結到 `PATH`。另支援 `flow://open?url=…` 連結（見 `docs/cli.md`）
- 統計 OSD（按 I）：選用的解碼器與顯示實作、來源色度與位元深度、解碼輸出排列、色彩與 HDR metadata、顯示格式、GPU 時間、丟棄／延遲幀與呈現延遲
- 繁體中文介面：選單、控制列、錯誤訊息與統計 OSD 依系統語言顯示英文或繁體中文
- MCP `statistics` tool：讀取顯示、丟棄、延遲幀、音訊 underrun、呈現延遲、顯示 pass 數與 GPU 時間，以及選用的實作與影片的來源、解碼輸出、顯示格式
- 設定檔 `~/.config/flow/settings.json`（允許註解）：音量、靜音、速度、旋轉、統計 OSD 與 MCP server 的起始值，存檔後立即生效；有錯誤時以提示列出（見 `docs/settings.md`）
- 自訂快捷鍵 `~/.config/flow/input.conf`（格式同 mpv，可取代、新增或以 `ignore` 移除預設鍵），存檔後選單與控制列的提示立即更新
- 設定視窗（⌘,）：版面同系統設定，以左側側欄切換「一般」「介面」「影像」「音訊」「字幕」「快捷鍵」「MCP」「模組」頁面，可調整 `settings.json` 的所有鍵，直接寫入 `settings.json` 並保留手寫註解與順序，手改檔案後即時更新
- 設定視窗的搜尋：在側欄上方輸入設定名稱、`settings.json` 的鍵或快捷鍵，側欄只列出含符合設定的頁面
- 進度列縮圖預覽：指標停在進度列上時，上方顯示該位置的時間與最近關鍵幀的縮圖（HDR 影片轉為 SDR），由獨立的低優先權解碼器產生，不影響播放；可在設定視窗或以 `window.thumbnails` 關閉
- 響度正規化（設定視窗或 `audio.normalize`，預設關閉）：播放時依 EBU R128 量測響度，把音量調到 −18 LUFS；放大時不削波
- `sub.track`：選擇內嵌字幕軌（MCP 可讀寫）；開檔時依系統的偏好語言選擇字幕軌（語言未標明文字或地區時依標題區分，如「繁體中文」、`CHT`、`Português (Brasil)`），都不符合時選預設旗標的字幕軌
- `playback.tracks`：MCP 可讀取影片、音訊與字幕軌的清單（編碼、語言、標題、預設旗標與是否選用）；編碼名稱同 `ffprobe -codecs`
- `playback.schemes`：MCP 可讀取 `load` 能開啟的 URL scheme；MCP `load` 接受模組註冊的任何 scheme，不限本機檔案
- 統計 OSD 與 MCP `statistics` 列出字幕的解碼器與 renderer
- 字幕選單：`Subtitles` 選單可關閉字幕或選擇字幕軌（以語言與標題列出），J／⇧J 切換下一個／上一個字幕軌（同 mpv）
- 顯示內嵌字幕（MP4／MOV 的 mov_text）：以 libass 繪製，HDR 影片中字幕維持 SDR 白的亮度，不刺眼
- 色彩調整：亮度、對比、彩度、Gamma（−100–100），以 1–8 鍵（同 mpv）或 `Video` 選單調整，起始值可在設定視窗或 `settings.json` 設定，也可經 MCP 調整；語意同 mpv，HDR 影片以 SDR 參考白為基準，調整幅度與 SDR 一致
- HEVC 4:2:2、4:4:4（8／10-bit）與單色影片以硬體解碼播放（M4 Max）
- 字幕調整：延遲（Z／⇧Z，±0.1 秒）、大小（⇧F／⇧G）與位置（R／⇧R），同 mpv 的 `sub-delay`、`sub-scale`、`sub-pos`；列在 `Subtitles` 選單，可經 MCP 調整，大小與位置的起始值可寫在 `settings.json`
- ProRes 422（Proxy、LT、HQ）、4444 與 4444 XQ 以硬體解碼播放；沒有 ProRes 硬體解碼器的晶片改用系統的軟體解碼器。4444 以 10-bit 顯示，alpha 不顯示
- VP9（MP4，Profile 0、2，8／10-bit 4:2:0）以硬體解碼播放，含 alt-ref 幀與 HDR10（PQ）
- 開啟 MKV、WebM（含 VP9、Opus）與 Ogg、FLAC、MP3、WAV 音訊檔；支援 Vorbis 音訊。MKV 的旋轉、像素長寬比與 HDR10 metadata 自動套用
- 開啟 MPEG-TS（`.ts`、`.m2ts`、`.mts`）、AVI 與 FLV：H.264／HEVC 以硬體解碼，HDR10 metadata 自動套用；MPEG-TS 的時間從 0 起算
- 顯示 MKV 內嵌的 ASS／SSA、SRT 與 WebVTT 字幕：ASS 的樣式與特效以 libass 完整呈現，使用 MKV 附帶的字型；seek 到一句字幕的中途時，該句立即顯示
- 控制面板：控制列的調整按鈕在畫面右側開啟、再按一次或按 Esc 關閉，播放中以滑桿調整亮度、對比、彩度、Gamma 與字幕軌、字幕的延遲、大小、位置，並顯示目前的值；不同於預設值的控制項旁顯示重設鈕，雙擊滑桿也回到預設值
- 軟體解碼（FFmpeg）：播放 VP8、MPEG-1／2、MPEG-4 Part 2、H.264 High 10／4:2:2／4:4:4（10-bit 以下）與 VP9 Profile 1、3（4:2:2、4:4:4），畫面直接解碼到 GPU 可讀的記憶體、不複製；硬體解碼器無法建立或解碼中失敗時，H.264、HEVC、VP9 改以軟體解碼繼續播放
- AV1（8-bit 與 10-bit，含 HDR10 與 film grain）以 dav1d 軟體解碼播放，畫面直接解碼到 GPU 可讀的記憶體、不複製
- 停用模組：在 `settings.json` 的 `modules.disabled` 列出模組 id（如 `dev.lanstar.flow.libass`），存檔後立即生效；唯一提供必要功能的模組照常啟用。MCP 可讀取 `modules.list`（各模組是否啟用與原因）並寫入 `modules.disabled`
- 高品質縮放器：Lanczos、EWA Lanczos、Spline36、Catmull-Rom、Mitchell，以設定 `render.scale` 選擇（預設仍為 bilinear）；縮放光域以 `render.scale-light` 選擇，預設升頻在 sigmoid 光、降頻在線性光（同 mpv）
- 設定視窗的「影像」頁面：旋轉、色彩調整，以及縮放器、縮放光域、銳化、HDR tone mapping 與 dither 的起始值；選項含模組提供的實作
- 設定視窗的「快捷鍵」頁面：列出所有快捷鍵與 `input.conf` 的改動，可新增、編輯、移除或回復預設，直接寫入 `input.conf` 並保留手寫註解與順序
- 設定視窗的「模組」頁面：以開關啟用、停用模組（寫入 `settings.json` 的 `modules.disabled`），並列出無法關閉、啟用失敗或需要重新啟動的原因；需要重新啟動時可直接按「重新啟動」
- 縮放後的自適應銳化（CAS），以設定 `render.sharpen` 調整強度（預設關閉）
- 「正在播放」與媒體鍵：控制中心與選單列顯示檔名、進度與播放狀態；媒體鍵、控制中心與耳機可播放、暫停、前後跳 10 秒與拖曳位置
- 「關於 Flow」視窗：版本、授權與第三方聲明，以及 FFmpeg、FriBidi（LGPL）原始碼的下載位置
- 續播：再次開啟看到一半的檔案時，從上次停止的位置繼續播放；播完或停在結尾附近的從頭播放。播放紀錄存在 `~/Library/Application Support/dev.lanstar.flow/`
- 每個檔案記住播放時調整的速度、音量、靜音、旋轉、色彩與字幕大小、位置，再次開啟時套用（同 mpv 的 watch later）
- 播放 AC-3、E-AC-3、DTS 與 TrueHD 音訊（多聲道降混為立體聲）

### Improvement

- 使用者 shader 中互不相依的 pass 改在 GPU 上並行，Anime4K 等多 pass shader 每幀的 GPU 時間少約 2～5%
- 統計 OSD 更易讀：字級放大、背景加深，每個數值前標示名稱（如原色、轉換函數、矩陣、範圍），依影像、色彩、顯示、輸出、音訊、字幕、輸入分段對齊；視窗高度不足時分為 2–3 欄
- 顯示字幕時的 CPU 用量降低：沒有動畫的字幕不再逐幀重新排版，只在換句時繪製
- 播放中停用模組即改用其他模組，不必重新開檔：解碼器、音訊輸出、字幕 renderer 與顯示隨即換用，播放位置與暫停維持；重新啟用時改回
- 10-bit SDR 影片全螢幕播放時由顯示硬體直接疊合（Metal HUD 顯示 Direct），不再每幀經 WindowServer 以 GPU 合成
- Flow.app 縮小 2.1 MB（13.4 → 11.3 MB），DMG 改以 LZMA 壓縮，下載約少 25%
- 主執行檔再小 0.36 MB（約 7%）：字幕排版函式庫拿掉用不到的功能，字幕畫面不變；介面與設定改為大小優先編譯
- 主執行檔再小 0.39 MB（約 8%）：解碼與字幕模組不產生 C 型別的反射資訊、log 改經共用函式發出、契約型別拿掉用不到的 Hashable 與 Codable、不再編入只供 benchmark 用的 probe、各模組共用相同的泛型程式碼；播放的程式碼不變
- 第一次開啟字幕、調整色彩或使用縮放器時，畫面不再停頓：所需的 GPU 程式改在背景準備，期間照常播放
- 視窗上方的標題改為與控制列同款的膠囊，包住視窗按鈕與標題，取代漸層
- 統計 OSD 開檔時先顯示「正在載入統計資料…」，有資料即顯示，不再先出現空白小框、等約 1 秒才展開；數字位數變化時面板寬度不再跳動
- 逐幀往前改用已解碼的下一幀，不再每步從關鍵幀重新解碼，按住 `.` 時連續前進
- 播放時的 GPU 驅動記憶體減少約 65 MB（225 → 160 MB）
- 放大顯示（如 1080p 全螢幕於 4K）時的顯示 pass GPU 時間減少約 25%
- 音訊輸出 CPU 用量降低：正常速度時直接輸出、不經變速與混音節點，裝置 IO 緩衝改為 1024 frames
- 影片解碼保留的 surface 由 12 個降為 8 個，4K HEVC 播放時解碼服務記憶體約減少 150 MB
- 停止、換片或接著開純音訊檔時立即釋放上一部影片保留的畫面：4K HEVC 10-bit 之後解碼服務的記憶體約少 190 MB
- 播放時顯示執行緒的記憶體配置減少：GPU 時間改為每 16 幀量一次，不量的幀少 5 次配置；統計 OSD 開啟或經 MCP 讀取統計時仍逐幀量測
- 使用縮放器等多 pass 畫面時，拖動視窗大小或調整色彩不再每次重新配置 GPU 記憶體（4K 影片加縮放器原本每次約 66 MB），顯示執行緒每幀也少 2 次記憶體配置
- ProMotion 螢幕依影片幀率選擇更新率（如 24p 於 120Hz 用 24Hz），換螢幕時重新選擇
- 播放時 CPU 用量降低：讀檔與解碼改為批次進行，HDR 硬解不再每幀建立色彩空間；4K HDR 60p 含解碼服務約 20% → 13%（M4 Max）
- 單色影片改以 VideoToolbox 原生的單平面 luma 解碼，不再由解碼服務填入色度，其每幀指令數約減少 45%（M4 Max）
- HDR 播放時系統合成（WindowServer）的 GPU 用量降低：4K HDR10 60p 約 15% → 5%（M4 Max）
- 從 Finder 開啟影片到第一幀交給系統顯示約快 90 ms（約 350 → 260 ms，M4 Max）
- 連按 ← → 時，seek 以進行中 seek 的目標累加（同 mpv），不受畫面位置更新影響
- 無法播放或顯示時，錯誤詳情（MCP 與 log）列出每個解碼器與顯示實作不支援的原因（如 `12-bit is not supported`）
- 多 pass 畫面（縮放器、節點）加字幕時，供字幕重繪保留的畫面在 8-bit 輸出改為 10-bit，GPU 記憶體與讀寫減半（4K 約 66 → 33 MB）

### Fixed

- 音訊比畫面先播完時，之後的畫面以略快或略慢（至多 0.5%）的速度播放到結束
- MCP `statistics` 的 `framesRendered` 計入沒有 drawable 或 GPU 忙而未送去顯示的幀
- 統計 OSD 與 MCP `statistics` 的丟棄幀少算：沒有 drawable 或 GPU 忙而未畫出，或顯示執行緒停頓後追趕時選中的幀，未畫出就被下一幀取代時不計入
- 多聲道降混為立體聲時，響亮段落的樣本超過滿刻度、可能削波；改為解碼後先限制峰值
- M2TS 的 Blu-ray LPCM 音軌與私有串流中的 AAC（如 `ffmpeg -c copy` 轉成的 `.m2ts`）只有畫面、沒有聲音；改為可播放
- 暫停中連續往前逐幀超過已讀取的範圍時，系統負載高時偶爾多走一幀
- 開始播放時，系統負載高時播放時間偶爾短暫倒退，那時暫停則停在稍早的位置
- Frame Graph 的節點出錯而略過時若正好 seek，到達目標後畫面偶爾倒退一幀並重新處理一次
- 有 Frame Graph 時影像解碼器換用且輸出排列不同，換用後多重新處理一次
- 設定視窗改動設定（如重設滑桿）後，系統負載高時該值與播放器偶爾短暫跳回改動前的值
- 逐幀往前後，系統負載高時播放時間有時停在前一幀的位置
- 暫停中 seek 或逐幀後，系統負載高時播放時間有時停在 seek 的目標，而非畫面上的幀
- 暫停中 seek 的同時改變速度，播放時間偶爾停在 seek 的目標，而非畫面上的幀
- 視窗被遮住時暫停中 seek，系統負載高時播放時間有時同樣停在 seek 的目標，而非畫面上的幀
- seek、續播或逐幀後開始播放時，聲音播出前播放時間短暫倒退；藍牙耳機約 0.2 秒
- 播放沒有音訊（或音訊已播完）的影片時，在 seek 後畫面出現前改變速度，偶爾仍以原本的速度播放，直到下次暫停、seek 或改變速度
- 統計 OSD 與 MCP `statistics` 的延遲幀把穩定的呈現延遲也算進去：GPU 負載重的 shader 使每幀都固定晚一個 refresh 時，畫面順暢、未丟幀，延遲幀卻與幀率同速增加；改為只計比平常的呈現延遲更晚的幀
- 結束 Flow 時，影片畫面上短暫浮現「No Video」空白畫面
- 控制列隱藏後，Window › Minimize（⌘M）與 File › Close（⌘W）停用，無法最小化或關閉視窗
- MPEG-TS 中途時鐘重設（換節目、剪接、串接的檔案）或回繞時，播放時間與 seek 跟著跳動、時長錯誤；改為接續成連續的時間，影音保持同步
- 縮放視窗或旋轉畫面時，影像在調整期間忽大忽小或變形
- 暫停中連續 seek 數次後（長 GOP 影片只要兩、三次）畫面不再更新，要恢復播放才繼續
- 拖曳進度列（關鍵幀 seek）時，字幕依畫面上的關鍵幀顯示，不再先顯示目標時間的字幕
- `cycle video.rotate` 與 `render.*` 選項回報 invalid value；改為順時針轉 90°、依序循環各選項
- `flow -c` 與 MCP 對同一個錯誤回報不同訊息；改為同一句英文
- 1× 與其他速度互相切換時，介面停頓約 0.3–0.5 秒（藍牙耳機）、聲音中斷且畫面倒退；改為立即生效且聲音連續
- 使用藍牙耳機時，開始播放或暫停後繼續會讓介面停頓約 0.15–0.3 秒
- 開啟無法播放的檔案（如不是影音檔）時卸載正在播放的影片；改為保留並顯示錯誤
- 播放中變更 `video.rotate` 時視窗不跟著調整比例
- 開檔或播放失敗時顯示內部錯誤字串（如 `allCandidatesFailed(...)`），改為說明原因的訊息
- 睡眠喚醒或切換 GPU 後，影片不再停住直到下一個關鍵幀，改從目前位置繼續
- 開檔失敗後，播放位置與長度仍顯示被取代的媒體
- 點擊播放／暫停按鈕時按鈕寬度改變，使時間文字位移、進度條長度跳動
- 關閉或切換影片後，音訊解碼器與其緩衝不會釋放
- 影片解碼失敗且沒有其他解碼器可用時，錯誤訊息未列出失敗原因
- 讀取檔案失敗時當成播放結束，未顯示錯誤
- 播放中音訊無法解碼時，改用其他音訊解碼器，都不行則只播放畫面（純音訊檔顯示錯誤），seek 後不再重試失敗的解碼器
- Display P3 與其他非 BT.709／BT.2020 色域的 HDR（PQ／HLG）影片以 SDR 曲線顯示，亮度與色彩錯誤
- Display P3 的 SDR 影片以 sRGB 曲線顯示，與其他影片的 BT.709 曲線不一致
- 換到取樣率或聲道數不同的音訊裝置後，由系統在即時音訊執行緒轉換格式；改由解碼器重取樣到新裝置的格式
- 播放中換用解碼器全部失敗時，錯誤詳情漏列載入時已失敗的解碼器
- 統計 OSD 與 MCP `statistics` 的 media source 為該 scheme 的第一個實作，而不是實際開啟檔案的
- 播放中切換字幕軌時，若新字幕軌的元件建立較慢，影音可能停住
- 重排序很深的 H.264／HEVC（如未標明重排序深度的低解析度影片）在關鍵幀或結尾一次送出多幀時，超過佇列的幀被丟棄
- 字幕的半透明邊緣蓋在超白（limited range 高於白色）的畫面上時偏亮；改為混合在實際顯示的值上
- H.264／HEVC 影片的時間戳缺失或錯誤（如有 B 幀卻 PTS 等於 DTS）時畫面順序錯亂或卡住；改依碼流的顯示順序播放並修正時間戳（同 mpv）
- 顯示實作不支援字幕合成時，之後的縮放、旋轉與色彩調整都不再生效
- 讀檔緩慢時連續拖動進度列，最後的位置可能被略過，播放停住直到下一次 seek
- 影音交錯不佳的檔案，在一軌的讀取緩衝滿時另一軌可能用完而停頓
- 換到格式不同的音訊裝置時（或同時音訊解碼失敗），可能啟動兩個音訊解碼，之後沒有聲音，關閉影片時可能卡住
- 字幕軌切換完成前改回原本的字幕軌或關閉字幕時，仍切到中途選的字幕軌
- 暫停或 seek 時若音訊正好在校正時鐘，暫停後的播放位置可能繼續前進，或 seek 後回到原位置
- 換用解碼器、解碼器重設（睡眠喚醒、換 GPU）與換到格式不同的音訊裝置時，對 MCP 與 log 回報一次 seek（`seek` Event、`playback.state` 暫時為 `seeking`），播完後發生則離開 `ended`
