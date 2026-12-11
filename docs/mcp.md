# MCP

> 讓 AI agent（Claude Code 等 MCP client）控制 Flow：開檔、播放、seek、調整音量、速度與全螢幕等 Property、讀取播放狀態與統計。

Flow 內建 MCP server，以 Streamable HTTP 提供於 `http://127.0.0.1:17996/mcp`。所有 tool 都經 `PlayerAPI`（Command、Property 與統計）操作播放器，與 UI 和快捷鍵走同一條路。

## 啟用

預設關閉。在 [`settings.json`](settings.md#settingsjson) 加入：

```jsonc
{
    "mcp.enabled": true,
    "mcp.port": 18000,   // 選用，預設 17996
}
```

存檔後立即開始或停止監聽，改 port 時移到新的 port；刪除 `mcp.enabled` 或設為 `false` 即停用。

- Flow 須保持開啟；啟用時 server 隨 Flow 啟動開始監聽。
- port 被佔用時不會啟動，錯誤寫入系統 log（見[疑難排解](#疑難排解)）。
- agent 不能經 `set` 或 `command`（`set`、`add`、`cycle`）修改 `mcp.*`，以免關掉或移走自己連線的 server。

## 連線

以下以 server 名稱 `flow` 為例；改過 `mcp.port` 時，URL 的 port 須一併修改。

### CLI

```sh
claude mcp add --transport http flow http://127.0.0.1:17996/mcp   # Claude Code
codex mcp add flow --url http://127.0.0.1:17996/mcp               # Codex CLI
gemini mcp add --transport http flow http://127.0.0.1:17996/mcp   # Gemini CLI
pi mcp add flow --url http://127.0.0.1:17996/mcp                  # Pi
```

### 設定檔

| Client | 設定檔 | 內容 |
|---|---|---|
| Cursor | `~/.cursor/mcp.json` | `{"mcpServers":{"flow":{"url":"http://127.0.0.1:17996/mcp"}}}` |
| VS Code（Copilot） | `.vscode/mcp.json` | `{"servers":{"flow":{"type":"http","url":"http://127.0.0.1:17996/mcp"}}}` |
| Windsurf | `~/.codeium/windsurf/mcp_config.json` | `{"mcpServers":{"flow":{"serverUrl":"http://127.0.0.1:17996/mcp"}}}` |
| opencode | `opencode.json` | `{"mcp":{"flow":{"type":"remote","url":"http://127.0.0.1:17996/mcp"}}}` |

設定檔已有其他 server 時，只合併 `flow` 這一項。

### 只支援 stdio 的 client

Claude Desktop 等只支援 stdio 的 client，經 [`mcp-remote`](https://www.npmjs.com/package/mcp-remote) 轉接（Claude Desktop 的設定檔為 `~/Library/Application Support/Claude/claude_desktop_config.json`）：

```json
{ "mcpServers": { "flow": { "command": "npx", "args": ["-y", "mcp-remote", "http://127.0.0.1:17996/mcp"] } } }
```

其他 client 依其文件填入上述 URL。

## Tools

除 `statistics` 外，每個 tool 執行後都回傳[播放狀態](#播放狀態)，讓 agent 直接看到結果。

| Tool | 參數 | 說明 |
|---|---|---|
| `load` | `url`：本機檔案的絕對路徑（可用 `~`），或 scheme 在 `playback.schemes` 內的 URL（如 `https://`） | 開啟並開始播放，取代已開啟的媒體；開不了（路徑不存在、伺服器回錯誤、不是影音檔）時回錯誤，不影響目前媒體 |
| `play` | — | 繼續播放；播完後從頭播放 |
| `pause` | — | 暫停 |
| `stop` | — | 卸載媒體 |
| `seek` | `seconds`：≥ 0；`relative`：`true` 時 `seconds` 為相對位移，可為負（預設 `false`）；`mode`：`exact`（預設）或 `keyframe` | 超出範圍時取 0 或長度。相對 seek 以進行中 seek 的目標為基準，連續呼叫會累加。`exact` 顯示目標幀；`keyframe` 跳到之前的關鍵幀，較快 |
| `command` | `command`：一行指令，如 `cycle video.rotate`、`add audio.volume -5`、`frame-step -1`；含空白的參數加引號 | 同 [`flow -c`](cli.md#command)；`tools/list` 的說明由播放器的 Command 目錄產生，列出各 Command 的用法與說明，含模組登記的 |
| `set` | `property`、`value` | 設定可寫的 Property，見下文 |
| `status` | — | 讀取播放狀態 |
| `statistics` | — | 讀取[統計](#統計)，不回傳播放狀態 |

`set` 接受[清單](properties.md#清單)中 `mcp.*` 以外可寫的 Property，`tools/list` 由播放器的 Property 目錄產生，列出各自的型別與範圍。`value` 為 JSON 數字、布林、字串、字串陣列（`modules.disabled`）、物件陣列（`render.frame-nodes`、`render.display-nodes`，類型與參數見 `render.node-types`）或 `null`（如以 `sub.track` 關閉字幕）；整數 Property 須為整數；音量、色彩調整等超出範圍時取最近的值，`video.rotate` 須為 90 的倍數。

參數錯誤或指令失敗時，結果標為 `isError` 並附原因，agent 可修正後重試；Command 的錯誤與 `flow -c` 相同（如 `invalid value for audio.volume`）。播放器的錯誤寫成 `code: 訊息 (detail)`，如 `notLoaded: No file is open.`（未開啟媒體時的 `play`、`pause`、`seek`）；`code` 見[錯誤](architecture/player-api.md#錯誤)。訊息一律為英文，不隨 App 的語言改變。

`status`、`statistics` 標為唯讀（`readOnlyHint`），其他 tool 標為非破壞性（`destructiveHint: false`），client 可據此決定是否需要使用者確認。

## 播放狀態

每個 Property 的值，見 [`properties.md`](properties.md#清單)：

```json
{"audio.mute":false,"audio.normalize":false,"audio.passthrough":false,"audio.volume":100,"mcp.enabled":true,"mcp.port":17996,"modules.disabled":[],"modules.list":[{"id":"dev.lanstar.flow.file","isActive":true,"isDisabled":false,"name":"File","needsRestart":false,"onlyProviderOf":[]}],"playback.duration":90,"playback.error":null,"playback.path":"/Users/me/Movies/clip.mp4","playback.paused":false,"playback.position":12.346,"playback.rate":1,"playback.schemes":["dav","davs","file","http","https","smb"],"playback.seekable":true,"playback.state":"playing","playback.tracks":[{"codec":"h264","isDefault":true,"isSelected":true,"kind":"video","number":1},{"codec":"aac","isDefault":true,"isSelected":true,"kind":"audio","language":"eng","number":1},{"codec":"mov_text","isDefault":true,"isSelected":true,"kind":"subtitle","language":"eng","number":1},{"codec":"mov_text","isDefault":false,"isSelected":false,"kind":"subtitle","language":"eng","number":2,"title":"SDH"}],"sub.delay":0,"sub.pos":100,"sub.scale":1,"sub.track":1,"video.brightness":0,"video.contrast":0,"video.display-size":{"height":1080,"width":1920},"video.gamma":0,"video.rotate":0,"video.saturation":0,"video.sync":"display-resample","window.fullscreen":false,"window.keep-aspect":false,"window.statistics":false,"window.thumbnails":true}
```

- 時間為秒（精確到毫秒）；`playback.duration` 未知時為 `null`。
- `playback.tracks`：各軌的 `kind`、`number`、`codec`、`language`、`title`、`isDefault`、`isSelected`（見 [`properties.md`](properties.md#播放)），`language`、`title` 未標示時省略；以 `set` 寫 `sub.track` 為字幕軌的 `number` 即切換字幕，`null` 關閉。
- `modules.list`：各模組的 `id`、`name`、`version`、`source` 與 `placement`（第三方模組）、`isDisabled`、`isActive`、`needsRestart`、`failure`、`onlyProviderOf`（見 [`properties.md`](properties.md#模組)），範例只列出第一個；以 `set` 寫 `modules.disabled` 停用模組，`onlyProviderOf` 不為空者照常啟用。
- `playback.error` 只在 `playback.state` 為 `error` 時不為 `null`：`{"code":"cannotOpen","message":"The file can’t be opened.","detail":"…"}`。

## 統計

`statistics` 回傳 Flow 啟動以來的累計值（跨檔案；欄位同 [`PlayerStatistics`](architecture/player-api.md#統計)；`frameSegments` 例外，見下），兩次呼叫相減即區間值，另附目前媒體選用的實作與影片格式：

```json
{"components":{"audioDecoder":"ffmpeg-audio","audioOutput":"avaudio","demuxer":"ffmpeg","displayRuntime":"metal4","mediaSource":"file","presenter":"metal.layer","subtitleDecoder":null,"subtitleRenderer":null,"videoDecoder":"videotoolbox"},"display":{"decodedSurfaceBytes":25067520,"decodedSurfaces":8,"framesRedrawn":0,"framesSkipped":0,"framesSubmitted":2160,"gpuErrors":0,"gpuFrames":2160,"lastGPUTime":412000,"lastPassCount":1,"maxDecodedSurfaces":8,"maxInFlight":2,"passesEncoded":2160,"surfaceMismatches":0,"totalGPUTime":884736000},"planPassCount":1,"planRedrawPassCount":0,"playback":{"audioOverflowFrames":0,"audioUnderruns":0,"framesDropped":0,"framesHidden":0,"framesLate":1,"framesOverflowed":0,"framesPresented":2159,"framesRendered":2160,"presentationLatency":16842000},"sync":{"audioSpeed":1.00095,"mode":"display-resample","slips":0,"videoSpeed":1.001,"vsyncsPerFrame":5},"video":{…}}
```

- 時間（`lastGPUTime`、`totalGPUTime`、`presentationLatency`）為奈秒；每幀平均 GPU 時間為 `totalGPUTime / gpuFrames`。
- `playback`：顯示（`framesRendered` 送去顯示、`framesPresented` 實際上屏）、丟棄（`framesDropped` 選幀時略過或未繪製即被取代、`framesOverflowed` 佇列滿）、隱藏（`framesHidden` vsync 停住時，如視窗被遮住，消耗而未繪製，不計入 `framesDropped`）、延遲（`framesLate`，定義見[選幀](architecture/engine.md#時鐘與-av-同步)）幀，音訊 underrun 與呈現延遲。
- `sync`：實際的同步模式 `mode`（`display-resample` 或 `audio`，見 [`video.sync`](properties.md#影像)）；`videoSpeed`、`audioSpeed` 為量測的影片速度與音訊的重取樣比，`audio` 時為 1；`vsyncsPerFrame` 為每幀的刷新數（如 5、2.5），`audio` 時為 `null`；`slips` 為刷新格線從時鐘重建的次數。
- `display`：顯示 runtime 的提交、略過、pass 數、GPU 時間與解碼 surface；影片畫面建立前為 `null`。
- `planPassCount` 為目前顯示的 pass 數，須等於 `display.lastPassCount`；`planRedrawPassCount` 為同一幀只有字幕改變時重做的 pass 數（多 pass 且有字幕時），這種幀計入 `display.framesRedrawn`。
- `components`：選用的實作 ID（`mediaSource`、`demuxer`、`videoDecoder`、`audioDecoder`、`audioOutput`、`presenter`、`displayRuntime`、`subtitleDecoder`、`subtitleRenderer`）；未使用時（如字幕關閉）為 `null`。
- `frameSegments`：Frame Graph 的各段，依序（含 bypass 的段），沒有 Frame Graph 時為空：`runtime`、`nodes`（節點 id）、`bypassReason`（執行中為 `null`）、`outputFrames` 與 `time`（段自己 `next()` 的累計奈秒，不含等上游）、`frameRate`（輸出的每秒幀數，重定時的段與輸入不同；未知時為 `null`）；這兩個計數只屬於目前的檔案與 `render.frame-nodes`，換檔或清單改變時從 0 開始，相減前先確認兩次的段相同。每幀平均耗時為兩次呼叫的 `time` 差除以 `outputFrames` 差。`prereadFrames`：Frame Graph 已處理、等待顯示的幀數。
- `nodes`：先是 `render.frame-nodes` 各項的節點（沒有 Frame Graph 時仍列出略過的項目），再是提供給 Display Graph 的節點（依執行順序：依 hook，同一 hook 先模組的、再依 `render.user-shaders`、`render.display-nodes` 的順序），最後是 `render.display-nodes` 中未建立節點的項目，沒有影像時為空：`id`（節點 id，未建立節點的項目為其 `type`）、`position`（`frame` 或 `display`）、`type`（清單項目的類型，模組註冊的 Display 節點為 `null`）、`entry`（在 `render.frame-nodes`、`render.user-shaders` 或 `render.display-nodes` 中的索引，模組註冊的 Display 節點為 `null`）、`hook`（Display 節點的 hook，如 `main`、`plane(luma)`；Frame 節點與未建立節點的項目為 `null`）、`segment`（所在或被 bypass 的 `frameSegments` 索引，其他略過與 Display 節點為 `null`）、`pass`（Display 節點所在的 pass 索引，略過時為 `null`）、`skippedReason`（略過的原因，如 `bypassed`、`no node type …`、hook 未觸發時的 `linear is not available`；執行中為 `null`）、`bypassReason`（Display 節點的 pass 比一幀顯示得久而被 bypass 的原因，否則為 `null`）、`userShader`（使用者 shader 的名稱，其他為 `null`）、`gpuFrames` 與 `gpuTime`（Display 節點所在 pass 量到的幀數與累計奈秒，換 plan 時從 0 開始，每幀平均為兩次呼叫的差相除；兩次呼叫相隔 2 秒以內時逐幀量測，否則為抽樣），以及 `sharesPass`（該 pass 另含內建步驟，`gpuTime` 為整個 pass）。
- `video`：格式協商結果，沒有影像時為 `null`；列舉值為 Swift 的 case 名稱（如 `smpte2084`）：
    - `source`：容器與碼流標示的格式：`chromaFormat`（如 `4:2:0`、`4:0:0`）、位元深度、`color`（未標示的欄位為 `unspecified`）、`hdr`（亮度為 cd/m²，未標示的欄位省略，沒有時為 `null`）、`frameRate`（每秒幀數，未知時為 `null`）。
    - `pixelFormat`、`isNativeLayout`：解碼器的輸出排列，以及是否為解碼器的原生排列（`false` 表示解碼器內部轉換，見[解碼策略](architecture/engine.md#解碼策略)）。
    - `output`：顯示的 drawable 尺寸、格式與 `color`（`dynamicRange` 為 `extended` 即 EDR；`toneMapping` 為 `compositor` 時帶給系統的 `metadata`）；`sourceColor` 為補齊未標示欄位後實際轉換的來源色彩；`toneMapper` 為 HDR 實際的 tone mapping（`system` 為 compositor、`bt2390` 或節點 id，見 [`render.tonemap`](properties.md#渲染)），SDR 為 `null`。顯示建立前為 `null`。

4K HDR10 影片的 `video`：

```json
{"isNativeLayout":false,"output":{"color":{"dynamicRange":"extended","metadata":{"displayLuminance":[0.005,1000],"displayPrimaries":[[0.68,0.32],[0.265,0.69],[0.15,0.06],[0.3127,0.329]],"maxCLL":1000,"maxFALL":400},"primaries":"bt2020","toneMapping":"compositor","transfer":"smpte2084"},"pixelFormat":"rgb10a2Unorm","size":{"height":2160,"width":3840},"sourceColor":{"chromaLocation":"topLeft","matrix":"bt2020NCL","primaries":"bt2020","range":"limited","transfer":"smpte2084"},"toneMapper":"system"},"pixelFormat":"p010","source":{"bitDepth":10,"chromaBitDepth":10,"chromaFormat":"4:2:0","codec":"hevc","color":{"chromaLocation":"topLeft","matrix":"bt2020NCL","primaries":"bt2020","range":"limited","transfer":"smpte2084"},"frameRate":60,"hdr":{"displayLuminance":[0.005,1000],"displayPrimaries":[[0.68,0.32],[0.265,0.69],[0.15,0.06],[0.3127,0.329]],"maxCLL":1000,"maxFALL":400},"profile":2,"size":{"height":2160,"width":3840}}}
```

## 用 curl 測試

```sh
curl -s http://127.0.0.1:17996/mcp -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"status"}}'
```

不需先送 `initialize`，也不需 session。

## 安全

- 只監聽 `127.0.0.1`，其他機器連不到。
- Host 與 Origin 都必須是 `127.0.0.1` 或 `localhost`，擋下瀏覽器網頁的 DNS rebinding。
- 沒有身分驗證：啟用後，本機任何程式都能控制 Flow，能做的事與使用者在 UI 上相同。不需要時請停用。

## 限制

- 不支援 resources、prompts 與通知；狀態變化須呼叫 `status` 查詢。
- 不提供截圖。

## 疑難排解

```sh
lsof -nP -iTCP:17996 -sTCP:LISTEN                                     # 是否在監聽
log stream --predicate 'subsystem == "Flow" AND category == "FlowMCP"' # 啟動與錯誤 log
```

- 沒有監聽：確認 `settings.json` 沒有錯誤且 `mcp.enabled` 為 `true`；port 被佔用時改 `mcp.port`。
- 回應 403：請求的 Host 或 Origin 不是本機。
