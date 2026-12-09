# 模組開發

> 用 Swift 為 Flow 寫第三方模組，加入新的來源、容器格式或解碼器。

模組是一個 dylib，Flow 啟動時載入它，它再向 Flow 註冊元件，例如讀取 `smb://` 的 media source，或某種編碼的解碼器。你用 Swift SDK（`FlowModuleSDK`）實作，用 `flow-module` 建立專案、測試與打包成 `.flowmodule`。

**注意**：ABI 0 為預覽，任何版本都可能變更（見[版本](#版本)）。

## 快速開始

需要 Apple Silicon、macOS 26 以上與 Swift 6.2 以上（Xcode 或 Command Line Tools）。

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
| `Tests/HelloTests/HelloTests.swift` | 測試 |

- `--id` 為反向 DNS，不可用 `dev.lanstar.flow.` 開頭；`--name` 為顯示名稱，預設為資料夾名稱。
- 加 `--c` 改產生 C 專案，直接用 `flow_module.h`，規則寫在 header 的註解。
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
    static let uses: Set<Capability> = [.mediaSource]

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        try components.register(HelloSourceFactory())
    }
}

struct HelloSourceFactory: MediaSourceFactory {
    let id = "com.example.hello.source"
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

`uses` 列出你會註冊的 capability，註冊未列的會失敗。Flow 有多個實作可選時依偏好順序逐一嘗試，外部模組預設排在內建模組之後；要搶在內建的前面，在 manifest 設 [`placement`](#manifest)。

| capability | 註冊 | 誰呼叫、在哪 |
| --- | --- | --- |
| `.mediaSource` | `MediaSourceFactory` → `MediaSource` | 依 URL scheme 選用；`open`、`read` 可阻塞於 I/O |
| `.mediaDemuxer` | `DemuxerFactory` → `Demuxer` | `probe` 分數最高者；之後的呼叫都在同一條背景執行緒 |
| `.videoDecoder` | `VideoDecoderFactory` → `VideoDecoder` | 依 `support` 選用；幀須為 IOSurface-backed 的 `CVPixelBuffer`，交給 `FrameSink` |
| `.audioDecoder` | `AudioDecoderFactory` → `AudioDecoder` | 依 `support` 選用；PCM 寫入 `PCMSink` |
| `.subtitlesDecoder` | `SubtitleDecoderFactory` → `SubtitleDecoder` | 依 `support` 選用；事件寫入 `SubtitleEventSink` |

- `make`、`open` 拋錯時 Flow 改試下一個實作。
- 元件的方法都在 Flow 的背景執行緒呼叫，可阻塞；只有 `cancel` 可能來自任何執行緒，用來讓阻塞中的呼叫盡快返回。
- 各方法的細節寫在 SDK 的文件註解。

**Packet 的記憶體**：decoder 收到的 `packet.bytes` 只在 `decode` 期間有效，之後還要用就對 `packet.owner` 呼叫 `retain()`，用完 `release()`。demuxer 交出的 packet 指向自己的 buffer 時，以 `host.makeReference(to:)` 包住持有 buffer 的物件作為 `owner`，Flow 用完會釋放。

### 錯誤、log 與資料

- 拋 `ModuleError` 可指定代碼（如 `.resetRequired`）；其他 error 一律當成 `.failed`，訊息為其描述。
- `host.log(.info, "…")` 寫入 Flow 的 log，以 `log stream --predicate 'subsystem == "Flow" && category == "com.example.hello"'` 查看。
- `host.storageDirectory()` 是模組專屬的資料夾。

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
        let host = try TestHost(entry: { FlowModuleSDK.entry(HelloModule.self, host: $0, module: $1, error: $2) })
        try host.activate()
        let source = try host.mediaSources[0].open(#require(URL(string: "hello://world")))
        var bytes = [UInt8](repeating: 0, count: 8)
        #expect(try bytes.withUnsafeMutableBytes { try source.read(into: $0, at: 0) } == 5)
    }
}
```

- 入口以 closure 傳入，不要直接傳 `flowModuleV0`，否則測試裡會重複定義 `flow_module_v0`。
- `mediaSources`、`demuxers`、`videoDecoders`、`audioDecoders`、`subtitleDecoders` 是註冊的元件，會記錄輸出的幀、PCM 與字幕事件；`logs` 是模組寫的 log。
- `TestHost(entry:capabilities:storage:)` 可模擬較舊、缺少某些 capability 的 Flow。
- 檢查有沒有洩漏：`retire()` 並放開所有物件後，`isDestroyed` 應為 `true`，`liveReferences` 應為 0。

## 建置與打包

| 指令 | 作用 |
| --- | --- |
| `flow-module build` | 建置 arm64 release 並打包為 `.build/flow-module/<id>-<version>.flowmodule` |
| `flow-module verify <檔案>` | 以 Flow 安裝時的規則檢查 `.flowmodule` 或解開的 bundle |
| `flow-module run` | 建置後以 `--module` 開一個新的 Flow（見[啟動參數](cli.md#flowapp-的啟動參數)），Flow 結束後返回 |
| `flow-module install <檔案>` | 在 Flow 開啟 `.flowmodule`，確認後安裝（同在 Finder 開啟） |
| `flow-module pack --binary <dylib> --manifest <flowmodule.json>` | 不用 SwiftPM 時打包 |
| `flow-module checksum <檔案>` | 印出 SHA-256 |

- package 有多個 dynamic library 時，`build` 以 `--product` 指定。
- `--output` 指定輸出路徑；`--resources <資料夾>` 放進 `Contents/Resources/`；`--framework <dylib>`（可重複）放進 `Contents/Frameworks/`，以 `@loader_path/../Frameworks/` 連結。
- `run` 也接受已打包的 `.flowmodule`；`run` 與 `install` 以 `--app` 指定 Flow.app。
- 打包時自動以 `codesign -s -` 重簽並執行 `verify`。

`verify` 檢查以下各項；Flow 以 `--module` 載入時只檢查 `abi` 與 `requires`，自行打包的 bundle 發布前請先跑 `verify`。

- manifest 有效，id 合規則。
- binary 為 arm64、最低 macOS 版本不高於本機，且匯出 `flow_module_v<abi>`；`abi` 與 `requires` 為 Flow 支援的。
- 系統以外的依賴都在 `Contents/Frameworks/`，以 `@loader_path` 連結且 install name 不重複；symlink 不指到 bundle 外。
- 每個 dylib 都有完整的簽章（ad hoc 即可）。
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
| `id` | 必要；反向 DNS，也是模組資料夾的名稱 |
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
- **SDK**：`flow-module-sdk` 的 major 等於 ABI major，minor 隨新增的 capability；以 `from:` 引用即可取得同一 ABI 的更新。
- **`flow-module`**：與 Flow 同版本發行，請使用與目標 Flow 相同的版本。

## 常見問題

- **Console 出現「Class … is implemented in both」**：多個模組都靜態連結 SDK 時會出現，不影響運作。
