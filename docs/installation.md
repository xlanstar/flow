# 安裝

> 以 Homebrew 或 DMG 安裝 Flow，以及更新、解除安裝、從原始碼建置與安裝模組作者的工具 `flow-module`。

## 系統需求

- macOS 26 以上
- Apple Silicon

不支援 Intel Mac。

## Homebrew

```sh
brew install --cask xlanstar/tap/flow
```

homebrew/core 另有同名 formula `flow`，`brew` 指令須加 `--cask`。Cask 一併把命令列工具 `flow` 連結到 `PATH`（見 [`cli.md`](cli.md)），與該 formula 互斥；並安裝執行 VapourSynth 腳本所需的 formula `vapoursynth`（含 Python，見 [VapourSynth](architecture/modules.md#vapoursynth)）。

## DMG

1. 從 [GitHub Releases](https://github.com/xlanstar/flow/releases/latest) 下載 `Flow-<version>.dmg`。
2. 打開 DMG，把 `Flow.app` 拖到 `Applications`。

App 以 Developer ID 簽章並通過 Apple notarization，可直接開啟。命令列工具須自行連結，見 [`cli.md`](cli.md#安裝)。要執行 VapourSynth 腳本時，另以 Homebrew 安裝 VapourSynth：

```sh
brew install vapoursynth
```

## 更新

Flow 沒有自動更新。

- Homebrew：`brew upgrade --cask flow`
- DMG：下載新版，覆蓋 `/Applications/Flow.app`

## 解除安裝

```sh
brew uninstall --cask flow          # 只移除 app 與 flow
brew uninstall --zap --cask flow    # 一併移除設定與播放紀錄
brew uninstall vapoursynth          # 不再需要 VapourSynth 時
```

以 DMG 安裝時，刪除 `/Applications/Flow.app` 與自行建立的 `flow` 連結；要一併移除設定與播放紀錄時，再刪除：

- `~/.config/flow/`
- `~/Library/Application Support/dev.lanstar.flow/`
- `~/Library/Preferences/dev.lanstar.flow.plist`
- `~/Library/Saved Application State/dev.lanstar.flow.savedState`

## 從原始碼建置

需要 Xcode（版本見 `.xcode-version`）、XcodeGen 與 meson、ninja、cmake（`brew install xcodegen meson ninja cmake`）。Xcode 缺少 Metal Toolchain 時，先執行 `xcodebuild -downloadComponent MetalToolchain`。

```sh
git clone https://github.com/xlanstar/flow.git
cd flow
scripts/build-ffmpeg.sh       # 建置 FFmpeg XCFramework 到 Vendor/
scripts/build-libass.sh       # 建置 libass（含 FreeType、HarfBuzz）與 FriBidi XCFramework 到 Vendor/
scripts/build-dav1d.sh        # 建置 dav1d XCFramework 到 Vendor/
scripts/build-glslang.sh      # 建置 glslang、SPIRV-Cross XCFramework 到 Vendor/
scripts/build-libsmb2.sh      # 建置 libsmb2 XCFramework 到 Vendor/
scripts/build.sh              # 產生 Flow.xcodeproj 並產出 build/release/Flow.app
scripts/install.sh            # 建置並以發行版的 Cask 經 Homebrew 安裝
```

`scripts/install.sh` 經 local tap `local/flow` 安裝，同樣把 `flow` 連結到 `PATH`；再次執行即以新建置重新安裝。以 `brew uninstall --cask local/flow/flow` 移除。

- 開發時改以 Xcode 開啟 `Flow.xcodeproj`，執行 `FlowMac` scheme（修改 `project.yml` 或增刪檔案後以 `scripts/generate-project.sh` 重新產生）；首次建置須信任 Metal 的 build tool plugin。
- 本機建置為 ad hoc 簽章，只適合在自己的 Mac 使用；在其他 Mac 開啟須到「系統設定 › 隱私權與安全性」手動允許。

## flow-module

撰寫第三方模組的命令列工具 `flow-module`（用法見 [`module-sdk.md`](module-sdk.md)）以 Homebrew 的 formula 安裝，版本與 Flow 相同，一併安裝 `flow-module test` 執行的 `flow-module-conformance`：

```sh
brew install xlanstar/tap/flow-module
brew upgrade flow-module
brew uninstall flow-module
```

`build` 需要 Swift 6.2 以上的 toolchain（Xcode 或 Command Line Tools）；`run` 未指定 `--app` 時需要已安裝的 Flow。

## 疑難排解

- 開啟後顯示錯誤、無法播放任何影片：確認系統與晶片符合[系統需求](#系統需求)。
- 啟動與錯誤 log：`log stream --predicate 'subsystem == "Flow"'`
- 回報問題：[GitHub Issues](https://github.com/xlanstar/flow/issues)
