# 命令列

> 以 `flow` 從終端機開啟影片、對執行中的 Flow 下 Command，以及 `flow://open` 連結。

```sh
flow movie.mkv                      # 開啟並播放，從上次停止的位置繼續
flow --start=1:30 movie.mkv         # 從 1 分 30 秒開始
flow --pause --fullscreen movie.mkv # 全螢幕，停在第一幀
flow https://example.com/movie.mp4  # 開啟網址
flow -c seek -10                    # 後退 10 秒
```

`flow` 把檔案交給 Flow 後立即結束：Flow 未開啟時先啟動，已開啟時取代正在播放的影片，與從 Finder 開啟相同。

## 安裝

- Homebrew：[安裝 Cask](installation.md#homebrew) 時一併連結到 `PATH`。
- DMG：工具位於 App 內，自行連結：

  ```sh
  sudo mkdir -p /usr/local/bin
  sudo ln -sf /Applications/Flow.app/Contents/Helpers/flow /usr/local/bin/flow
  ```

homebrew/core 的 `flow` formula 也提供 `flow` 指令，兩者不能同時連結到 `PATH`。

## 選項

```
flow [options] <file|url>
flow --command <command> [<argument>...]
```

| 選項 | 說明 |
| --- | --- |
| `--start=<time>` | 起始位置，格式 `[[hh:]mm:]ss[.ms]`（同 mpv），超過長度時停在結尾；不給時依[播放紀錄](settings.md#播放紀錄)繼續 |
| `--pause` | 停在第一幀 |
| `--fullscreen` | 進入全螢幕 |
| `-c`、`--command` | 執行 Command，見 [Command](#command) |
| `-h`、`--help` | 顯示說明 |

- 一次開啟一個檔案或 URL；相對路徑以目前目錄解析，含 `://` 的引數視為 URL（scheme 須在 [`playback.schemes`](properties.md#播放) 內）。
- 選項可放在檔案之後；`--` 之後的引數都視為檔案。
- 開檔的結束碼：`0` 已交給 Flow、`64` 引數錯誤、`66` 檔案不存在或是資料夾、`69` 找不到或無法開啟 Flow.app。檔案無法播放時由 Flow 顯示錯誤，不反映在結束碼。

`flow` 優先開啟它所在的 Flow.app（`Contents/Helpers/` 的上兩層），不在 App 內時開啟系統登記的 Flow。

## Command

`--command`（`-c`）之後的引數合成一行指令，格式同 [`input.conf`](settings.md#inputconf) 的指令，交給執行中的 Flow 執行，執行完才結束：

```sh
flow -c pause                       # 暫停
flow -c cycle playback.paused       # 播放／暫停
flow -c seek 90 absolute            # 跳到 1 分 30 秒
flow -c add audio.volume -5         # 音量 −5
flow -c set video.sync audio        # 設定 Property
flow -c set sub.track no            # 關閉字幕
flow -c cycle sub.track             # 下一個字幕軌
flow -c "cycle window.fullscreen"   # 也可整行加引號
```

- 可用的 Command 與參數見[按鍵綁定](architecture/player-api.md#按鍵綁定)：`seek`、`set`、`add`、`cycle`、`play`、`pause`、`stop`、`frame-step`、`playlist-prev`、`playlist-next`，及模組登記的 Command。
- `--command` 須是第一個引數，不與檔案或其他選項並用；它之後的引數都屬於指令，可以 `-` 開頭（`seek -10`）。引數以空白合成一行後依 `input.conf` 的寫法解析，含空白的值須在該行內加引號：`flow -c 'set <property> "a b"'`。
- 指令須為一行、不含換行等控制字元，且不超過 4096 bytes（UTF-8），否則為引數錯誤。
- Flow 未開啟時不會啟動 Flow。
- 結束碼：`0` 已執行、`1` 指令無效或執行失敗（錯誤印到 stderr，同 [MCP](mcp.md#tools) 的訊息）、`64` 引數錯誤、`69` Flow 未開啟、`74` 與 Flow 通訊失敗。

Flow 啟動時在使用者的暫存資料夾（`getconf DARWIN_USER_TEMP_DIR`，僅該使用者可存取）建立 Unix socket `dev.lanstar.flow.sock`，結束時移除，並只接受同一使用者的連線。每個連線送一行指令，Flow 執行後回一行 `ok` 或 `error: <訊息>`；超過 4096 bytes 的行回 `error: command too long`，連線後 2 秒內未送完一行則關閉連線。同時開著兩個 Flow 時，由後啟動的接收 Command；它結束時移除 socket，先啟動的不會接手，`flow -c` 回報 Flow 未開啟，結束並重新開啟 Flow 後恢復。

## Flow.app 的啟動參數

直接啟動 Flow.app 時可加的參數，`flow` 不轉交；Flow 已開啟時須先結束：

```sh
open -a Flow --args --module ~/Developer/Example.flowmodule
```

| 參數 | 說明 |
| --- | --- |
| `--module <目錄>` | 載入未安裝的第三方模組（解開的 `.flowmodule` bundle），可重複；只在該次執行，取代同 id 的已安裝模組。相對路徑以工作目錄解析（`open` 為 `/`），見[外部模組](architecture/modules.md#外部模組) |
| `--safe-mode` | 不載入任何外部模組；啟動時按住 ⇧ 亦同 |

## URL scheme

`flow` 經 `flow://open` 連結把檔案與選項交給 Flow；其他程式與網頁也可使用：

```
flow://open?url=<URL>&start=<秒>&pause=1&fullscreen=1
```

| 參數 | 說明 |
| --- | --- |
| `url` | 必填，percent-encoded 的絕對 URL；本機檔案為 `file:///…` |
| `start` | 起始秒數，≥ 0 |
| `pause` | `1`、`true` 或 `yes` 時停在第一幀 |
| `fullscreen` | `1`、`true` 或 `yes` 時進入全螢幕 |

只接受上述參數；無效或未知的參數忽略，沒有 `url` 時不動作。連結不能執行 Command 或修改其他 Property，因為網頁也能開啟連結；Command 只經上述 socket。
