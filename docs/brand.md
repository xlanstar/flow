# Brand

> The mark, colors and app icon, and the script that draws them.

`scripts/generate-brand.py` generates `brand/`, `Apps/FlowMac/AppIcon.icon`, and the website's `favicon.svg`, `apple-touch-icon.png`, `og.png` and `og-zh-TW.png`. To change geometry or colors, edit the script and run it again; never edit its output, by hand or in Icon Composer.

It needs `brew install svgo librsvg`. The text in the preview images also needs the fonts Inter Display and Inter; the Chinese in `og-zh-TW.png` uses the system's PingFang TC.

```sh
scripts/generate-brand.py                 # write every output; SVGO optimizes the SVGs, except favicon.svg
scripts/generate-brand.py --png tmp/brand # also render brand/ to PNG previews
uv run --with fonttools scripts/generate-brand.py --wordmark InterDisplay-SemiBold.otf  # outline the wordmark again
```

| `brand/` | Use |
|---|---|
| `flow-mark.svg` | The mark: volume bars that form a play button |
| `flow-mark-small.svg` | Aligned to pixels, for 32 px and below |
| `flow-wordmark.svg` | The wordmark, outlined from Inter Display SemiBold (OFL-1.1) |
| `flow-lockup.svg`, `flow-lockup-ink.svg` | Mark and wordmark, for dark and light backgrounds |
| `flow-appicon.svg` | A flat app icon without Liquid Glass; not used by the website or the DMG |
| `flow-sheet.svg` | Overview of construction, sizes, lockups and playback states |
| `flow-mark.json` | The mark's geometry for the website's logo and home page |
| `flow-readme-dark.png`, `flow-readme-light.png` | README header, 1280 × 640 @2x |

| Name | Color | Use |
|---|---|---|
| INK | `#0B0B0C` | Background |
| LIGHT | `#F4F1EA` | Mark and text |
| SIGNAL | `#FF5A1F` | The only accent: the playhead |
| TRACE | `#5FD4FF` | Annotations and construction lines, sparingly |

The `og` images and the README header share one composition: 24 volume bars, one second at 24 fps. The first 20 are outlines; the last four and the playhead are the mark. No glows or gradients.
