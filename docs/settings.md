# 設定

> Flow 的設定檔與按鍵綁定、保存位置與重設方式，以及不保存的播放屬性。

## settings.json

設定寫在 `~/.config/flow/settings.json`，可手改或在[設定視窗](#設定視窗)修改，存檔後立即生效，不必重新開啟 Flow。檔案不存在時全部使用預設值。

```jsonc
// ~/.config/flow/settings.json
{
    "audio.volume": 60,     // 開檔時的音量
    "playback.rate": 1.25,
    "mcp.enabled": true,    // 啟用 MCP server
}
```

- **格式**：JSON，另允許 `//`、`/* */` 註解與結尾逗號。鍵為 Property 名稱，只有一層，值為數字、布林、字串、字串陣列或物件陣列（`render.frame-nodes`、`render.display-nodes`，一行一個物件）。
- **鍵**：

    | 鍵 | 型別 | 預設 | 說明 |
    | --- | --- | --- | --- |
    | `audio.volume` | 數字 | `100` | 音量（%），0–100 |
    | `audio.mute` | 布林 | `false` | 靜音 |
    | `audio.normalize` | 布林 | `false` | 響度正規化，見 [`properties.md`](properties.md#音訊) |
    | `audio.passthrough` | 布林 | `false` | 音訊直通，不在設定視窗，見 [`properties.md`](properties.md#音訊) |
    | `playback.rate` | 數字 | `1` | 速度，0.25–4 |
    | `video.rotate` | 整數 | `0` | 順時針旋轉，90 的倍數 |
    | `video.brightness` | 整數 | `0` | 亮度，−100–100 |
    | `video.contrast` | 整數 | `0` | 對比，−100–100 |
    | `video.saturation` | 整數 | `0` | 彩度，−100–100 |
    | `video.gamma` | 整數 | `0` | Gamma，−100–100 |
    | `video.sync` | 字串 | `"display-resample"` | 同步方式：`display-resample`、`audio`，見 [`properties.md`](properties.md#影像) |
    | `render.scale` | 字串 | `"bilinear"` | 縮放器，見 [`properties.md`](properties.md#渲染) |
    | `render.scale-light` | 字串 | `"auto"` | 縮放光域：`auto`、`linear`、`sigmoid`、`gamma` |
    | `render.sharpen` | 整數 | `0` | 銳化強度，0–100，0 為關閉 |
    | `render.dither` | 字串 | `"auto"` | Dither：`auto`、`no`、`ordered` 或 `render.ditherers` 的 id，見 [`properties.md`](properties.md#渲染) |
    | `render.tonemap` | 字串 | `"auto"` | HDR tone mapping：`auto`、`system`、`bt2390` 或 `render.tonemappers` 的 id，見 [`properties.md`](properties.md#渲染) |
    | `render.frame-nodes` | 物件陣列 | `[]` | Frame Graph 的節點，每項為 `{"type": …, "bypass": false, …參數}`，`type` 為 `render.node-types` 的 id；參數不合類型時改用預設值，見 [`properties.md`](properties.md#渲染) |
    | `render.display-nodes` | 物件陣列 | `[]` | Display Graph 的節點，格式同 `render.frame-nodes`；使用者 shader 為 `{"type": "user-shader.<檔名>", "bypass": false, …//!PARAM}`（如 `"user-shader.FSRCNNX_x2_8-0-4-1.glsl"`），檔案放在[模組的資料夾](#保存位置) |
    | `sub.scale` | 數字 | `1` | 字幕字級倍率，0.1–10 |
    | `sub.pos` | 整數 | `100` | 字幕位置，0（影片頂端）–100（原始位置） |
    | `window.keep-aspect` | 布林 | `false` | 視窗維持影片長寬比，見 [`properties.md`](properties.md#視窗) |
    | `window.statistics` | 布林 | `false` | 顯示統計 OSD |
    | `window.thumbnails` | 布林 | `true` | 在進度列上顯示縮圖 |
    | `mcp.enabled` | 布林 | `false` | 啟用 MCP server，見 [`mcp.md`](mcp.md#啟用) |
    | `mcp.port` | 整數 | `17996` | MCP server 的 port，1–65535 |
    | `modules.disabled` | 字串陣列 | `[]` | 停用的模組 id（如 `"dev.lanstar.flow.libass"`），見 [`properties.md`](properties.md#模組) |
    | `vapoursynth.path` | 字串 | `""` | VapourSynth 的 `libvsscript.dylib`，空為尋找 Homebrew 的安裝，見 [VapourSynth](architecture/modules.md#vapoursynth) |

- **生效**：設定的值即 Property 的起始值；行為見 [`properties.md`](properties.md#清單)。以控制列、快捷鍵或 MCP 調整的值優先，直到該鍵在 `settings.json` 被改掉；調整不寫回檔案。
- **錯誤**：Flow 以提示列出問題。語法錯誤（附行與欄）時整個檔案不套用、保留先前的設定；不明的鍵、不能寫在設定檔的 Property（如 `playback.paused`）與無效的值只略過該鍵，其餘照常套用。速度、音量、色彩與字幕調整超出範圍時取最近的值；`mcp.port` 超出 1–65535、`video.rotate` 不是 90 的倍數為無效值。
- **舊鍵**：啟動時、讀取設定檔前，`render.user-shaders` 的每個名稱改寫為 `render.display-nodes` 的一項（接在已有的項目之後，參數取 `render.user-shader-opts` 中該檔 `//!PARAM` 有的，`ENUM` 的索引改為名稱；解析不了的檔案不帶參數），並刪除這兩個鍵；讀不到、有語法錯誤或寫不進時不改檔，下次啟動再試。

## 設定視窗

`Flow › Settings…`（⌘,）就是 `settings.json` 與 `input.conf` 的編輯器，版面同系統設定，以左側側欄切換頁面，頁面分為四組：

| 組 | 頁面 | 內容 |
| --- | --- | --- |
| 播放器 | 一般 | 起始速度、[語言](#語言)、`settings.json` 的位置 |
| 播放器 | 介面 | 維持影片長寬比、統計 OSD、進度列縮圖；重設控制列位置 |
| 影音 | 影像 | 旋轉、色彩調整、縮放器、縮放光域、銳化、HDR tone mapping、dither、同步方式（`video.sync`） |
| 影音 | 處理 | 預先處理：Frame Graph 的節點清單（`render.frame-nodes`）；後處理：Display Graph 的節點清單（`render.display-nodes`），含使用者 shader；流程：目前影片經過的處理；有模組提供節點類型，或清單中有項目時才顯示 |
| 影音 | 音訊 | 音量、靜音、響度正規化 |
| 影音 | 字幕 | 字幕大小與位置 |
| 控制 | 快捷鍵 | 編輯 [`input.conf`](#inputconf) |
| 控制 | MCP | 啟用 [MCP server](mcp.md) 與 port |
| 擴充功能 | 模組 | 各模組的開關（寫入 `modules.disabled`）、第三方模組的安裝、更新與解除安裝，與模組自己的設定；模組的頁面接在其後 |

- 側欄上方的搜尋欄以頁面或設定的名稱（介面語言或英文）、`settings.json` 的鍵（如 `video.brightness`）找設定，「快捷鍵」頁面另比對指令名稱與完整的按鍵（如 `⌘F`、`SPACE`），「模組」頁面比對模組名稱。側欄只列出符合的頁面，名稱下方列出符合的設定；顯示中的頁面不符合時切到第一個。
- 改動立即寫入檔案並生效；只改動該鍵的值，或在最後一個鍵之後新增，手寫的註解與順序都保留。`render.frame-nodes`、`render.display-nodes` 只改動該項目變更的參數，清單內的註解與其他項目的無效值都保留：註解隨其下（或同一行）的項目移動，移除項目時留在原處；其他編輯器剛存的內容不會被蓋掉。`settings.json` 是連結時寫到連結指向的檔案。
- 以其他編輯器存檔後，視窗立即顯示新的值；檔案中的問題列在編輯它的頁面最上方。`settings.json` 有語法錯誤時無法在視窗中修改，先修正檔案。
- 「模組」頁面的開關立即停用或啟用模組；播放中的影片隨即改用其他模組，重新啟用時改回；沒有其他模組提供的功能（如字幕）隨即關閉。唯一提供必要功能的模組（如顯示）無法關閉，開關下方列出原因；啟用失敗與需要重新啟動的模組也列出原因；有需要重新啟動的模組時，頁面上方的「重新啟動」按鈕結束並重新開啟 Flow。
- 「模組」頁面把已安裝的模組與經審查的 [Community Modules](architecture/modules.md#community-modules) 依名稱列在同一個清單，第三方模組列出版本、GitHub repository（`<owner>/<repo>` 連結；從檔案安裝的顯示「檔案」）、說明與偏好順序（不在最後時）。最上方依序為：
    - **搜尋**：比對名稱、id、說明與 repository。
    - **篩選**：「已安裝」與「未安裝」擇一或都不選；「隱藏內建模組」預設開啟。每次開啟頁面時還原。
    - **加入**：「選擇檔案…」或「從 GitHub 安裝…」（repository、release、模組的資料夾或 `.flowmodule` 的下載網址）；也可把 `.flowmodule` 拖到頁面上，或在 Finder 開啟（或拖到 Dock 圖示）。
- 安裝第三方模組（含按清單中的「安裝」）前先確認版本、來源、需要的能力、提供的格式與偏好順序；模組未經簽章，Flow 無法保證其行為，且以 Flow 的權限執行，只安裝信任的模組。「⋯」選單可在 Finder 中顯示模組的資料夾，或解除安裝（重新啟動後移除，資料保留）。「檢查更新」查詢從 GitHub 或 Community Modules 安裝的模組，有新版時該列顯示「更新到」，同樣經確認後安裝。見[安裝](architecture/modules.md#安裝)。
- 每次開啟「模組」頁面時重新讀取 Community Modules；讀不到時用上次的副本，沒有副本時在清單最後顯示原因與「再試一次」。
- 拖曳滑桿時，停止 0.3 秒後才寫入。滑桿不同於預設值時旁邊顯示重設鈕；按下或雙擊滑桿寫回預設值。
- 「影像」頁面的縮放器、tone mapping 與 dither 列出內建的選項與模組提供的實作（`render.scalers`、`render.tonemappers`、`render.ditherers`）；`settings.json` 寫的實作不在其中時（如模組已停用）仍列出。
- 「處理」頁面以兩份清單編輯節點，操作相同：預先處理（`render.frame-nodes`）在顯示前依清單順序處理解碼後的每一幀；後處理（`render.display-nodes`）在繪製畫面時執行，順序先依節點的 hook，同一 hook 才依清單。沒有該圖的節點類型也沒有項目時不顯示該清單。
    - **加入、移除與排序**：「+」選單依模組分組列出該圖可加入的節點類型（`render.node-types`），加入的節點帶參數的預設值並展開；同一類型可加入多次。按一下，或在取得焦點的列按空白鍵或 Return 選取，「−」與 Delete 鍵移除選取的一列；拖曳、右鍵選單或 VoiceOver 的「上移」「下移」排序。
    - **開關**：每列的勾選框寫入該項目的 `bypass`，取消勾選時保留參數與位置。
    - **參數**：選取一列時在列內展開（沒有參數的列不顯示展開箭頭，選取時反白），依類型宣告的種類：數值為滑桿（同「影像」頁面；沒有上下限的為數字欄位，按 Return 或離開欄位時寫入）、布林為開關、選項與檔案為選單；數值與選項不同於預設值時旁邊顯示重設鈕。檔案選單列出已匯入的檔案，以「匯入…」或把檔案拖到該列匯入到模組的資料夾（見[保存位置](#保存位置)）；只能在此匯入，MCP、CLI 與 `flow://` 只能指定已匯入的名稱。播放中或暫停時，改動立即顯示在畫面上。
    - **每列的資訊**：名稱、所屬模組，後處理另以標籤列出 hook（使用者 shader 為 `//!HOOK`，其他節點在播放時列出）；播放中另顯示每幀耗時（預先處理為所在段的，後處理為其各 pass 的 GPU 時間）與改變幀率時的輸出幀率。
    - **沒有作用的原因**：開啟的節點沒有作用時，列下以圖示加文字說明，播放照常：無法建立（如腳本錯誤、shader 編譯失敗）、逾時或太慢而被旁通（太慢的後處理節點稍後自動再試，改用負擔較輕的設定時立即再試，見[編譯](architecture/rendering.md#編譯)）、以目前的影片、視窗大小與設定沒有步驟改變畫面（如不需放大、hook 未觸發），並附引擎回報的英文原因。節點只要有一個改變畫面的步驟在執行即為正常，不列出略過的步驟；只存下紋理供其他步驟讀取的不算。統計依項目的位置且類型相符才對應到列。
    - **類型未註冊**：保留在清單中，以類型 id 顯示並說明原因（所屬的第三方模組已停用時指出該模組），可移除。
    - **清單無效**：清單中有不是節點的項目（如缺少 `type`）時整份清單無效，顯示原因且無法在視窗中修改，先修正檔案。
- 後處理清單的使用者 shader：「匯入…」或把 `.glsl`、`.metal` 拖到清單，複製到模組的資料夾（同名取代，見[保存位置](#保存位置)），尚無該 shader 的項目時加入清單；只能在此匯入。清單下方的「使用者 shader」展開後列出匯入的檔案與其 `//!HOOK`：「+」再加入一個項目，垃圾桶確認後刪除檔案並移除其所有項目；從清單移除節點不刪除檔案。「在 Finder 中顯示」打開該資料夾，並選取選取中的 shader。
- 「處理」頁面的流程為唯讀清單，依序列出目前影片的 Frame Graph 各段（節點、runtime、每幀耗時、輸出幀率或旁通原因）、略過的項目（旁通的不以警告標示），與 Display Graph 各 hook 的節點（所在 pass 與其 GPU 每幀耗時，與內建步驟同一 pass 的節點標示為整個 pass 的耗時，或略過原因；`render.display-nodes` 中沒有作用的項目的節點與逾時旁通的節點以警告標示，同一項目有其他節點改變畫面，或項目已關閉的不標示）。節點以 ID 顯示；頁面顯示時每秒讀取一次[統計](architecture/player-api.md#統計)，未顯示時不讀取。
- 「快捷鍵」頁面列出所有快捷鍵與 `input.conf` 的改動（已更改、已新增、已移除），可新增、編輯、移除或回復預設；按鍵與指令的寫法同 `input.conf`，參數不符時列出該 Command 的用法。編輯只換掉該鍵那一行的指令，新增的接在檔尾，移除預設的鍵寫成 `KEY ignore`，回復預設刪除該鍵的行；其餘的行與註解不動。`input.conf` 無法讀取時無法修改。

## input.conf

自訂快捷鍵寫在 `~/.config/flow/input.conf`，格式同 mpv：每行一個按鍵與一行指令，蓋過[預設的快捷鍵](getting-started.md#快捷鍵)，存檔後選單與控制列的提示立即更新。也可在[設定視窗](#設定視窗)的「快捷鍵」頁面編輯。

```sh
# ~/.config/flow/input.conf
RIGHT    seek 10                  # 取代預設的 5 秒
Meta+r   cycle video.rotate       # 新增：⌘R 旋轉
Meta+j   set sub.track no         # 新增：⌘J 關閉字幕
m        ignore                   # 移除預設的 M
```

- **按鍵**：修飾鍵 `Ctrl+`、`Alt+`、`Shift+`、`Meta+`（⌘）在前；特殊鍵如 `SPACE`、`ENTER`、`LEFT`；其他為單一字元，分大小寫（`M` 即 Shift+M）。完整規則見[按鍵綁定](architecture/player-api.md#按鍵綁定)。
- **指令**：`seek`、`set`、`add`、`cycle`、`play`、`pause`、`stop`、`frame-step`、`playlist-prev`、`playlist-next`，參數見[按鍵綁定](architecture/player-api.md#按鍵綁定)；`ignore` 移除該鍵的預設綁定。
- **引號**：參數含空白或以 `#` 開頭時加雙引號（`"a b"`，`\"`、`\\` 等跳脫）或單引號（原樣），同 mpv；引號外以 `#` 開頭的字起為註解。
- **錯誤**：無法解析的行以提示列出行號，其餘照常套用。

## 語言

介面依系統的偏好語言顯示英文、繁體中文、簡體中文、日文、韓文、德文、法文或西班牙文，其他語言顯示英文。只改 Flow 的語言：在「系統設定 › 一般 › 語言與地區」的「App」加入 Flow（設定視窗「一般」頁面的按鈕直接打開該處），或：

```sh
defaults write dev.lanstar.flow AppleLanguages '(zh-Hant)'   # 繁體中文；其他語言為 zh-Hans、ja、ko、de、fr、es、en
defaults delete dev.lanstar.flow AppleLanguages              # 跟隨系統
```

MCP 的輸出、log 與 Property、Command 名稱不翻譯（見[本地化](architecture/player-api.md#本地化)）。

## 播放紀錄

Flow 記住每個檔案停止的位置與播放時做的調整，再次開啟時直接從該處繼續播放並套用調整，不詢問（同 mpv 的 `save-position-on-quit` 與 IINA）。

- **續播**：以拖放、`File › Open…`、Finder、歡迎視窗的最近播放或 ⌘← ⌘→ 開啟時續播；MCP 的 `load` 從頭播放。在前 5 秒內停止，或停在最後 5%（至少 10 秒）內的，從頭播放；播完的下次也從頭播放。
- **調整**：播放時改的速度、音量、靜音、旋轉、亮度、對比、彩度、Gamma、字幕大小與字幕位置，記在該檔案；調回 `settings.json` 的值（沒寫時為預設值）即不再記住。再次開啟該檔案時，記住的值優先於 `settings.json` 與前一個檔案留下的調整；沒記住的項目照常沿用前一個檔案的調整。任何方式開啟（含 MCP 的 `load`）都套用。其他項目（如縮放器、字幕延遲、字幕軌）不記住。
- **保存時機**：暫停、seek、播完、開啟其他檔案、結束 Flow 時，以及播放中每 30 秒；寫入在背景進行，不影響播放。
- **紀錄**：以檔案路徑（網路來源為 URL）區分，檔案移動或改名後視為新的檔案。存在 `~/Library/Application Support/dev.lanstar.flow/`（見[保存位置](#保存位置)），刪除即清除所有紀錄。
- **最近播放**：歡迎視窗依上次播放時間列出最近的 20 個檔案；從最近播放移除或清除全部即忘記這些檔案的位置與調整。

## 保存位置

| 路徑 | 內容 |
| --- | --- |
| `~/.config/flow/` | `settings.json`、`input.conf`；Flow 啟動時建立此資料夾 |
| `~/Library/Application Support/dev.lanstar.flow/` | [播放紀錄](#播放紀錄)（SwiftData 的 `Library.store`）；第一次開啟檔案時建立 |
| `~/Library/Application Support/dev.lanstar.flow/Modules/` | 模組的檔案（如匯入的腳本），每個模組一個以其 id 命名的資料夾；模組第一次使用時建立。使用者 shader 在 `dev.lanstar.flow.user-shaders/` |
| `~/Library/Application Support/dev.lanstar.flow/Installed Modules/` | 安裝的第三方模組，每個模組一個以其 id 命名的資料夾（`receipt.json` 與各版本的 bundle）；`.staging/` 為安裝中解開的檔案，啟動時清除已結束的行程留下的；`.loading` 記錄載入中的模組，`.launches/` 記錄啟動不到 10 秒的 Flow，見[復原](architecture/modules.md#復原)與[安裝](architecture/modules.md#安裝) |
| `~/Library/Caches/dev.lanstar.flow/UserShaders/` | 使用者 shader 編譯結果的快取，可隨時刪除 |
| `~/Library/Caches/dev.lanstar.flow/community-modules` | [Community Modules](architecture/modules.md#community-modules) 清單的副本，可隨時刪除 |
| `~/Library/Preferences/dev.lanstar.flow.plist` | 控制列位置、語言 |
| `~/Library/Saved Application State/dev.lanstar.flow.savedState` | macOS 保存的視窗狀態 |

## 重設

刪除 `settings.json`、`input.conf` 即回到預設值。結束 Flow 後執行，刪除全部設定、播放紀錄與視窗狀態：

```sh
rm -rf ~/.config/flow
rm -rf ~/Library/Application\ Support/dev.lanstar.flow   # 播放紀錄、模組的檔案與已安裝的模組
defaults delete dev.lanstar.flow
rm -rf ~/Library/Saved\ Application\ State/dev.lanstar.flow.savedState
```

連同 App 一併移除見 [`installation.md`](installation.md#解除安裝)。

## 播放屬性

由控制列、控制面板、快捷鍵或 [MCP](mcp.md) 調整，不寫入設定：開啟新檔案時保留，結束 Flow 後回到 `settings.json` 的值或預設值；其中部分項目另記在播放中的檔案，再次開啟時套用（見[播放紀錄](#播放紀錄)）。清單與行為見 [`properties.md`](properties.md)。

| 項目 | 預設 | 範圍 | 調整方式 |
| --- | --- | --- | --- |
| 音量 | 100% | 0–100% | 控制列、↑ ↓、MCP `audio.volume` |
| 靜音 | 關 | | 控制列、M、MCP `audio.mute` |
| 響度正規化 | 關 | | MCP `audio.normalize` |
| 速度 | 1× | 0.25–4×，控制列與快捷鍵為 0.5–2× | 控制列、[ ]、MCP `playback.rate` |
| 旋轉 | 0° | 90° 的倍數，順時針 | 控制面板、MCP `video.rotate` |
| 亮度、對比、彩度、Gamma | 0 | −100–100 | 控制面板、1–8、MCP `video.brightness`、`video.contrast`、`video.saturation`、`video.gamma` |
| 縮放器 | 雙線性 | 自動、雙線性或 `render.scalers` 的縮放器 | 控制面板、MCP `render.scale` |
| 縮放光域 | 自動 | 自動、線性、Sigmoid、Gamma；雙線性時停用 | 控制面板、MCP `render.scale-light` |
| 銳化 | 0（關閉） | 0–100 | 控制面板、MCP `render.sharpen` |
| Dither | 自動 | 自動、關閉、Ordered 或 `render.ditherers` 的實作 | MCP `render.dither` |
| HDR tone mapping | 自動（系統） | 自動、系統、BT.2390 或 `render.tonemappers` 的實作 | MCP `render.tonemap` |
| 字幕軌 | 符合系統偏好語言的字幕軌，否則有預設旗標的字幕軌 | 關閉或檔案中的字幕軌；每次開檔重新選擇 | 控制面板、`Subtitles` 選單、J ⇧J、MCP `sub.track` |
| 字幕延遲 | 0 s | −3600–3600 s，負值為提早 | 控制面板、`Subtitles` 選單、Z ⇧Z、MCP `sub.delay` |
| 字幕大小 | 1× | 0.1–10×，控制面板為 0.5–2× | 控制面板、`Subtitles` 選單、⇧F ⇧G、MCP `sub.scale` |
| 字幕位置 | 100（原始位置） | 0（影片頂端）–100 | 控制面板、`Subtitles` 選單、R ⇧R、MCP `sub.pos` |

快捷鍵見 [`getting-started.md`](getting-started.md#快捷鍵)。
