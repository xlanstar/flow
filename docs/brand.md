# Brand

`brand/`、`Apps/FlowMac/AppIcon.icon` 與網站的 `favicon.svg`、`apple-touch-icon.png`、`og.png` 皆由 `scripts/generate-brand.py` 產生；修改幾何或配色時改腳本後重跑，不直接編輯輸出檔，也不在 Icon Composer 修改 `AppIcon.icon`。

需要 `brew install svgo librsvg`；`og.png` 與 README 預覽圖的文字需安裝 Inter Display 與 Inter，中文用系統的 PingFang TC。

```sh
scripts/generate-brand.py                # 重新產生全部輸出，SVG 以 SVGO 最佳化（favicon.svg 除外）
scripts/generate-brand.py --png tmp/brand # 另輸出 brand/ 的 PNG 預覽
uv run --with fonttools scripts/generate-brand.py --wordmark InterDisplay-SemiBold.otf  # 重描 wordmark
```

| `brand/` | 用途 |
|---|---|
| `flow-mark.svg` | 主圖形：音量條輪廓構成播放鍵 |
| `flow-mark-small.svg` | 32 px 以下的像素對齊版 |
| `flow-wordmark.svg` | Wordmark 外框（Inter Display SemiBold，OFL-1.1） |
| `flow-lockup.svg`／`flow-lockup-ink.svg` | 圖形加 wordmark，深底／淺底用 |
| `flow-appicon.svg` | 非 Liquid Glass 的平面 App 圖示；網站與 DMG 不使用 |
| `flow-sheet.svg` | 構造、尺寸、lockup 與播放狀態總覽 |
| `flow-mark.json` | 主圖形幾何與播放鍵包絡，供網站 Logo 與首頁 SignalPath（`website/src/components/site/logo.tsx`、`website/src/components/home/signal-path.tsx`） |
| `flow-readme-dark.png`／`flow-readme-light.png` | README 頂端預覽圖，1280 × 640 @2x，依系統深淺色切換 |

| 名稱 | 色碼 | 用途 |
|---|---|---|
| INK | `#0B0B0C` | 底色 |
| LIGHT | `#F4F1EA` | 圖形與文字 |
| SIGNAL | `#FF5A1F` | 唯一強調色，播放點 |
| TRACE | `#5FD4FF` | 標註與構造線，少量使用 |

`og.png` 與 README 預覽圖共用同一構圖：24 根音量條（24 fps 的一秒），前 20 根只描輪廓，最後 4 根與播放點即主圖形；不使用光暈或漸層。
