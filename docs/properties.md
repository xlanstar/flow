# Properties

> 播放器 Property 的設計規則與行為。型別、預設值與範圍以程式碼為準：`FlowController` 的 `BuiltinProperties.swift`（內建；名稱在 `FlowPlayerAPI` 的 `PlayerVocabulary.swift`）與 `FlowUI` 的 `FrontendVocabulary+FlowUI.swift`（App）。Command／Property 系統見 [`player-api.md`](architecture/player-api.md#commandproperty-系統)。

## 設計

- **名稱**：`類別.名稱`（借鏡 mpv），Swift 以 `PropertyKey` 的靜態常數存取（如 `.audioVolume`），或以名稱與 `PropertyValue` 存取。
- **目錄**：只有登記的 Property 存在；型別、預設值、唯讀、可否保存與正規化都由登記的 `PropertyDescriptor` 決定，自建同名的 `PropertyKey` 改變不了（見[目錄](architecture/player-api.md#commandproperty-系統)）。
- **擁有者**：核心會讀寫的 Property 內建於 `FlowController`，名稱（`PropertyKey`）在 `FlowPlayerAPI`；`modules.*` 由 `FlowComposition` 登記、`render.sharpen` 由 `FlowEffects` 登記、`render.user-shaders` 與 `render.user-shader-opts` 由 `FlowUserShaders` 登記（名稱同在 `FlowPlayerAPI`），`vapoursynth.path` 由 `FlowVapourSynth` 登記；只有 App 使用的（`window.fullscreen`、`window.keep-aspect`、`window.statistics`、`mcp.*`）由 `FlowUI` 的 `FrontendVocabulary.flowUI` 登記，模組的經 `ModuleContext.vocabulary` 登記、隨模組停用撤銷，核心不認得它們（見[擁有者](architecture/player-api.md#commandproperty-系統)）。
- **未登記**：讀取未登記的 Property 得到值型別的佔位值（`false`、`0`、空值或 `nil`），登記後即為其值。
- **可寫與唯讀**：可寫 Property 表達使用者意圖，引擎觀察後套用；唯讀 Property 只由引擎回報狀態。
- **寫入**：先正規化（如超出範圍取最近的值）再存入；未登記、唯讀或無效值拋 `PropertyError`。依名稱寫入時，數字可寫入整數 Property（須為整數）與時間 Property（秒）。未開啟媒體時照常存入，開檔時套用。
- **文字、加減與循環**：`set` 以文字寫入（如 `set sub.track no`），`add` 對數值 Property 加減，`cycle` 切換 Bool，或移到下一個選軌（`sub.track`）、選項（`render.*`）或步階（`playback.rate`、`video.rotate`）（見 [Command](architecture/player-api.md#commandproperty-系統)）；`playback.rate` 的步階即控制列的速度選單。
- **觀察**：值改變時才通知；SwiftUI 讀 `value(of:)` 會自動更新。
- **保存**：可保存的 Property 可寫在 [`settings.json`](settings.md#settingsjson)，作為起始值；執行期的調整不寫入設定，開啟新檔案時保留，結束 Flow 後回到設定或預設值（見[分層](architecture/player-api.md#commandproperty-系統)）。App 另為每個檔案記住部分調整，作為單檔覆寫（見[播放紀錄](settings.md#播放紀錄)）。

```swift
try player.set(.audioVolume, to: 50)
let token = player.observe(.playbackPosition) { position in … }
```

由控制列、快捷鍵調整見 [`settings.md`](settings.md#播放屬性)；MCP 可讀取全部 Property、設定可寫的 Property，見 [`mcp.md`](mcp.md#tools)。

## 清單

### 播放

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `playback.state` | 唯讀 | `idle`（未開啟媒體）、`loading`、`ready`（已載入、尚未播放）、`playing`、`paused`、`seeking`、`ended`（播完，保留最後一幀）或 `error`；轉移見[狀態機](architecture/engine.md#狀態機與-seek) |
| `playback.path` | 唯讀 | 開啟中的檔案路徑（非檔案時為 URL，同 mpv `path`）；開始載入時設定，`stop` 與失敗後為 `nil`。不為 `nil` 即已開啟媒體 |
| `playback.error` | 唯讀 | 失敗原因（[`PlayerError`](architecture/player-api.md#錯誤)），只在 `playback.state` 為 `error` 時不為 `nil` |
| `playback.position` | 唯讀 | 播放中每 0.25 秒更新；暫停、seek、播完時立即更新；開檔、`stop`、開檔失敗後歸零 |
| `playback.duration` | 唯讀 | 未開啟媒體或長度未知時為 `nil` |
| `playback.seekable` | 唯讀 | 能否改變播放位置（同 mpv `seekable`）：直播與不支援 range 的伺服器為 `false`，此時 `seek` 與往回的 `frame-step` 拋 `notSeekable`、播放繼續，App 停用進度列與 seek 快捷鍵；未開啟媒體時為 `false`（見[狀態機與 Seek](architecture/engine.md#狀態機與-seek)） |
| `playback.tracks` | 唯讀 | 影片、音訊與字幕軌的清單（同 mpv `track-list`），依容器順序，資料與附件串流除外；每項為 `kind`（`video`、`audio`、`subtitle`）、`number`（同類中從 1 起的序號，字幕軌即 `sub.track` 的值）、`codec`（FFmpeg 的編碼名稱，同 `ffprobe -codecs`）、`language`、`title`、`isDefault`（容器的預設旗標）與 `isSelected`（播放中的軌：影音為載入時選用的軌，字幕為 `sub.track` 實際啟用的軌）。開檔時（`fileLoaded` 之前）設定，字幕軌切換完成時更新；未開啟媒體時為空 |
| `playback.schemes` | 唯讀 | `load` 能開啟的 URL scheme（同 mpv `protocol-list`），即已註冊的 `MediaSourceFactory` 的 scheme，小寫、排序；模組啟用或停用時更新。內建模組為 `dav`、`davs`、`file`、`http`、`https`、`smb` |
| `playback.paused` | 可寫 | 使用者的暫停意圖，而非播放狀態。`load` 開始載入時寫入其 `paused` 參數（預設 `false`，新檔案直接播放）。播完時變為 `true` 並保留最後一幀（mpv `keep-open`），再設為 `false` 從頭播放。`play`、`pause` Command 即寫入此值 |
| `playback.rate` | 可寫 | 變速時音調不變 |

### 音訊

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `audio.volume` | 可寫 | 音量（%） |
| `audio.mute` | 可寫 | 不改變 `audio.volume` |
| `audio.normalize` | 可寫 | 播放時量測響度（EBU R128），調到 −18 LUFS；放大時不削波，不壓縮動態。與 `audio.volume` 相乘（見[響度正規化](architecture/audio.md#響度正規化)） |
| `audio.passthrough` | 可寫 | AC-3、E-AC-3、DTS、TrueHD 不解碼，原樣送到擴大機或電視；只在 `playback.rate` 為 1 且音訊輸出支援直通時，否則照常解碼。直通時 `audio.volume` 與 `audio.normalize` 不作用，`audio.mute` 送出靜音（見 [Passthrough](architecture/audio.md#passthrough)）。設定視窗不列出，以 `settings.json` 或 MCP 設定 |

### 影像

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `video.rotate` | 可寫 | 疊加在影片本身旋轉之上的順時針角度；變更時重新編譯 Display Graph 並更新 `video.display-size`，`window.keep-aspect` 開啟時 App 的視窗跟著調整比例。`cycle` 順時針轉 90°（`down` 逆時針） |
| `video.brightness` | 可寫 | 亮度，−100～100，0 為不調整；同 mpv `brightness`（加 `brightness/100`）。變更時重新編譯 Display Graph（見[內建步驟](architecture/rendering.md#內建步驟)，含 HDR 的處理） |
| `video.contrast` | 可寫 | 對比，−100～100；以黑為支點乘 `1 + contrast/100`（mpv `contrast`） |
| `video.saturation` | 可寫 | 彩度，−100～100；−100 為灰階（mpv `saturation`） |
| `video.gamma` | 可寫 | Gamma，−100～100；正值調亮中間調，黑與白不變（mpv `gamma`） |
| `video.sync` | 可寫 | 同步方式（同 mpv `video-sync`）：`display-resample`（預設）在最高刷新率為實際播放幀率的整數倍或半整數倍（1% 內）時，每幀顯示固定次數的刷新，影片與音訊速度調整至多 1%（音高跟著變，23.976p 為 1.7 cents）；條件不符、音訊直通或設為 `audio` 時依音訊時鐘丟／重複幀（見[同步模式](architecture/engine.md#時鐘與-av-同步)） |
| `video.display-size` | 唯讀 | 套用像素長寬比與旋轉（含 `video.rotate`）後的影片尺寸（像素），由影片軌的幾何算出，與視窗無關；開檔時（`fileLoaded` 之前）設定，未開啟媒體或沒有影像時為 `nil`。App 依它在開檔時調整視窗大小，`window.keep-aspect` 開啟時並鎖定比例 |

### 渲染

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `render.scale` | 可寫 | 縮放器：`bilinear`（預設）、`auto`（`render.scalers` 的第一個，即 `lanczos`）或 `render.scalers` 中的 id（見 [Effects](architecture/modules.md#effects)）；該 id 不存在時為 bilinear。升頻、降頻皆用它；不需縮放時不作用。變更時重新編譯 Display Graph（見 [Hook Points](architecture/rendering.md#hook-points)） |
| `render.scale-light` | 可寫 | 縮放器作用的光域：`auto`（預設，同 mpv：升頻 sigmoid、降頻線性，HDR 為 gamma）、`linear`、`sigmoid`（HDR 為線性）、`gamma`；bilinear 一律 gamma（見[內建步驟](architecture/rendering.md#內建步驟)） |
| `render.scalers` | 唯讀 | 模組提供的縮放器 id，依偏好順序（`lanczos`、`ewa-lanczos`、`spline36`、`catmull-rom`、`mitchell`）；模組啟用或停用時更新 |
| `render.tonemap` | 可寫 | HDR 的 tone mapping 由誰做：`auto`（預設）在 compositor 能 tone map 來源時為 `system`，否則為 Graph；`system` 為 compositor，不能時同 `bt2390`；`bt2390` 為 Graph 的內建曲線；`render.tonemappers` 中的 id 為該節點，不存在或綁定失敗時為 `bt2390`。SDR 來源不作用。變更時重新編譯 Display Graph（見[內建步驟](architecture/rendering.md#內建步驟)）；實際的路徑見統計的 `toneMapper` |
| `render.tonemappers` | 唯讀 | 模組提供的 `tonemap` 節點 id，依偏好順序；模組啟用或停用時更新 |
| `render.dither` | 可寫 | 寫入 drawable 前的 dither：`auto`（預設）在畫面精度高於 drawable 時加（Minimal 不加），`no` 不加，`ordered` 為內建的 ordered dither，`render.ditherers` 中的 id 為該節點，不存在或綁定失敗時為 `ordered`；浮點 drawable 不加。變更時重新編譯 Display Graph（見[內建步驟](architecture/rendering.md#內建步驟)） |
| `render.ditherers` | 唯讀 | 模組提供的 `dither` 節點 id，依偏好順序；模組啟用或停用時更新 |
| `render.frame-nodes` | 可寫 | Frame Graph（預先處理）的節點，依序執行：物件陣列，每項為 `type`（`render.node-types` 的 id）、`bypass`（`true` 時略過該項）與該類型的參數，寫入時依類型的參數正規化，不存在的類型保留、編譯時略過（見[節點類型與參數](architecture/rendering.md#節點類型與參數)）。改變時重新編譯，結果不同才重建並從播放位置重新處理（見 [Frame Graph](architecture/rendering.md#frame-graph)）；不做單檔覆寫。各段的狀態見統計的 `frameSegments`、`nodes` |
| `render.display-nodes` | 可寫 | Display Graph 的節點，格式與正規化同 `render.frame-nodes`；各節點在其 hook 執行，同一 hook 內排在模組的節點之後、依此順序，類型不存在、屬 Frame Graph 或建立失敗的項目略過，`bypass` 的項目仍建立節點、不執行；掛在 `scale`、`tonemap`、`dither` 的略過（見[節點類型與參數](architecture/rendering.md#節點類型與參數)）。改變時在背景建立新的節點，沿用參數相同者，完成後重新編譯；不做單檔覆寫 |
| `render.node-types` | 唯讀 | 模組提供、`render.frame-nodes` 與 `render.display-nodes` 的項目可用的節點類型，依偏好順序：`id`、`title`、`runtime`、`graph`（實例所在的圖，`frame` 或 `display`）、`addable`（`false` 時由模組自己寫入，如 SVP，「處理」頁面不列為可加入）、`parameters`（`name`、`title`、`kind`、`default`）與各檔案參數已匯入的檔名（`files`）；模組啟用或停用、匯入檔案時更新 |
| `render.sharpen` | 可寫 | 縮放後的銳化強度，0（預設，不加步驟）–100；`FlowEffects` 停用時不存在（見 [Effects](architecture/modules.md#effects)） |
| `render.user-shaders` | 可寫 | 要執行的使用者 shader（已匯入的 `.glsl`、`.metal` 檔名），依序；同 mpv `glsl-shaders`，兩種格式可混排。含 `/` 或以 `.` 開頭的名稱與重複者無效。不存在或編譯失敗的 shader 略過，其餘照常執行；`FlowUserShaders` 停用時不存在（見 [UserShaders](architecture/modules.md#usershaders)） |
| `render.user-shader-opts` | 可寫 | 使用者 shader 的 `//!PARAM`，物件 `{參數: 值}`，值為數字或 `ENUM` 的名稱；同名參數套用到所有 shader（mpv `glsl-shader-opts`），超出範圍取最近的值，其他型別的值無效。一般與 `DYNAMIC` 參數下一幀即生效，`CONSTANT`／`DEFINE` 重新編譯該 shader，完成前沿用舊值 |

### 字幕

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `sub.track` | 可寫 | 字幕軌的序號，檔案中第一條字幕軌為 1，`nil` 為關閉（同 mpv `sid`）；不可保存。載入時依系統的偏好語言選擇，都不符合時設為第一條有預設旗標的字幕軌，否則 `nil`。播放中改變時切換字幕軌（影音不中斷），完成後寫入實際啟用的軌並發出 `trackSwitched`；超出檔案的序號、沒有影像、沒有可用的解碼器或 renderer、解碼失敗時為 `nil`（見[字幕](architecture/subtitles.md#軌道選擇)）。`cycle` 依序切換為 1、2…、關閉，到端點後繞回（`down` 反向，同 mpv `cycle sub`）；尚待關閉的超出序號視為最後一軌 |
| `sub.delay` | 可寫 | 字幕延後顯示的秒數，負值為提早（同 mpv `sub-delay`），−3600～3600，取到毫秒；不可保存，開啟新檔案時保留。暫停中也立即重繪（見[調整](architecture/subtitles.md#調整)） |
| `sub.scale` | 可寫 | 字幕字級倍率，0.1～10，取到 0.01，1 為原始大小（同 mpv `sub-scale`）；也作用於 ASS 字幕的特效字 |
| `sub.pos` | 可寫 | 字幕的垂直位置，0～100：100 為原始位置（影片底部），0 為影片頂端（同 mpv `sub-pos`）；只移動未明確定位的底部字幕 |

### 視窗

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `window.fullscreen` | 可寫 | App 套用到視窗，並回寫實際狀態（含系統綠色按鈕） |
| `window.keep-aspect` | 可寫 | 視窗鎖定影片的長寬比，`video.rotate` 時跟著調整（同 mpv `keepaspect-window`）；預設 `false`：視窗可為任意大小，影片置中並補黑邊，旋轉時視窗不變。開檔時兩者皆依影片調整視窗大小；改為 `true` 時視窗縮到影片的範圍 |
| `window.statistics` | 可寫 | 顯示[統計 OSD](architecture.md#可觀測性)；開啟媒體時才畫出，隱藏時不讀取統計 |
| `window.thumbnails` | 可寫 | 指標在進度列上時顯示該位置之前最近的關鍵幀縮圖；`false` 時立即釋放縮圖用的解碼器（見[縮圖](architecture/engine.md#縮圖)） |

### MCP

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `mcp.enabled` | 可寫 | App 依它啟動或停止 [MCP server](mcp.md#啟用)；MCP 本身不能寫入 `mcp.*` |
| `mcp.port` | 可寫 | MCP server 的 port，1–65535；改變時 server 移到新的 port |

### 模組

| Property | 寫入 | 行為 |
| --- | --- | --- |
| `modules.list` | 唯讀 | 各模組依偏好順序：`id`、`name`、`version`、`source` 與 `placement`（第三方模組的版本、來源與偏好順序：來源為 `file` 或 `github:<owner>/<repo>`，`--module` 為 `development`；`placement` 同 manifest 的 `"first"`、`"last"`、`{"before": id}`、`{"after": id}`；內建模組省略，見[安裝](architecture/modules.md#安裝)）、`isDisabled`（在 `modules.disabled` 中）、`isActive`（元件已註冊）、`needsRestart`（執行中解除安裝或升級，重新啟動後生效）、`failure`（啟用失敗的原因，成功後省略）與 `onlyProviderOf`（只有它提供的必要元件種類，如 `display runtime`）；模組啟用、停用或失敗時更新 |
| `modules.disabled` | 可寫 | 停用的模組 id，可保存；寫入時依差異啟用或停用，啟動時在模組啟用前讀取，停用的模組不建立。`onlyProviderOf` 不為空的模組照常啟用，其他模組補上該種類後隨即停用（見[啟用與停用](architecture/modules.md#啟用與停用)） |
| `vapoursynth.path` | 可寫 | VapourSynth 的 `libvsscript.dylib`，可保存；空（預設）為尋找 Homebrew 的安裝。改變時重新尋找；`FlowVapourSynth` 停用時不存在（見 [VapourSynth](architecture/modules.md#vapoursynth)） |
