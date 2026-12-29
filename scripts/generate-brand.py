#!/usr/bin/env python3
"""Generates Flow's brand assets from the mark geometry.

Writes brand/, Apps/FlowMac/AppIcon.icon, and the website's favicon, apple-touch-icon, and og images (docs/brand.md).
The wordmark outline is kept in brand/flow-wordmark.svg; --wordmark re-outlines it from a font (needs fontTools).

  scripts/generate-brand.py [--wordmark InterDisplay-SemiBold.otf] [--png DIR]
"""

import argparse
import json
import math
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "brand"
ICON = ROOT / "Apps/FlowMac/AppIcon.icon"
PUBLIC = ROOT / "website/public"

INK, LIGHT, SIGNAL, TRACE = "#0b0b0c", "#f4f1ea", "#ff5a1f", "#5fd4ff"
TILE_TOP, TILE_BOTTOM = "#262523", "#0e0e0f"

# 200 grid: pitch 38, bar 24, height step -38 down to a 24 dot; the envelope is a 53° play button.
BARS = [(12, 12, 176), (50, 31, 138), (88, 50, 100), (126, 69, 62)]
DOT = (164, 88)


def envelope(ox=0.0, oy=0.0):
    """The play-button outline tangent to every cap: (path data, apex).

    The caps' centers lie on one line, so the outline is that line pushed out by the cap radius.
    """
    r = 12
    (x0, y0, _), (x1, y1, _) = BARS[:2]
    slope = (y1 - y0) / (x1 - x0)
    norm = math.hypot(1, slope)
    cx, cy, axis = x0 + r, y0 + r, DOT[1] + r
    tx, ty = cx + r * slope / norm, cy - r / norm  # tangent point on the first cap
    apex = cx + (axis - cy + r * norm) / slope
    path = (
        f"M{num(ox + tx)} {num(oy + ty)}L{num(ox + apex)} {num(oy + axis)}"
        f"L{num(ox + tx)} {num(oy + 2 * axis - ty)}"
    )
    return path, (ox + apex, oy + axis)
# 16 grid for 32 px and below: pixel-aligned, three bars and a 2 px dot.
SMALL_BARS = [(3, 1, 14), (6, 3, 10), (9, 5, 6)]
SMALL_DOT = (12, 7)

# Icon Composer canvas: the mark spans 640 of 1024, nudged right because its mass sits left.
ICON_SCALE, ICON_X, ICON_Y = 3.2, 204, 192
WORDMARK_TEXT = "flow"
WORDMARK_TRACKING = -0.015  # em


def svg(width, height, body, defs="", view_box=None):
    view_box = view_box or f"0 0 {width} {height}"
    defs = f"\n  <defs>{defs}\n  </defs>" if defs else ""
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="{view_box}">'
        f"{defs}\n  {body}\n</svg>\n"
    )


def num(value):
    return f"{value:.2f}".rstrip("0").rstrip(".")


def pill(x, y, w, h, fill, k=1.0, ox=0.0, oy=0.0, extra=""):
    """A rounded bar; `fill=None` leaves the color to CSS."""
    fill_attr = f' fill="{fill}"' if fill else ""
    return (
        f'<rect x="{num(ox + x * k)}" y="{num(oy + y * k)}" width="{num(w * k)}" height="{num(h * k)}" '
        f'rx="{num(min(w, h) / 2 * k)}"{fill_attr}{extra}/>'
    )


def bars(fg=LIGHT, k=1.0, ox=0.0, oy=0.0):
    return "".join(pill(x, y, 24, h, fg, k, ox, oy) for x, y, h in BARS)


def dot(accent=SIGNAL, k=1.0, ox=0.0, oy=0.0):
    return pill(*DOT, 24, 24, accent, k, ox, oy)


def mark(fg=LIGHT, accent=SIGNAL):
    return bars(fg) + dot(accent)


def mark_small(fg=LIGHT, accent=SIGNAL):
    return "".join(pill(x, y, 2, h, fg) for x, y, h in SMALL_BARS) + pill(
        *SMALL_DOT, 2, 2, accent
    )


def paused(fg=LIGHT):
    return pill(69, 31, 24, 138, fg) + pill(107, 31, 24, 138, fg)


def buffering(fg=LIGHT, accent=SIGNAL):
    fades = [0.25, 0.45, 0.7, 1]
    return "".join(
        pill(x, 88, 24, 24, fg, extra=f' fill-opacity="{o}"')
        for (x, _, _), o in zip(BARS, fades)
    ) + dot(accent)


# Wordmark --------------------------------------------------------------------------------------


def outline_wordmark(font_path):
    """Returns (path data with the baseline at y = 0, view box) for WORDMARK_TEXT."""
    try:
        from fontTools.pens.boundsPen import BoundsPen
        from fontTools.pens.svgPathPen import SVGPathPen
        from fontTools.pens.transformPen import TransformPen
        from fontTools.ttLib import TTFont
    except ImportError:
        sys.exit(
            "generate-brand: --wordmark needs fontTools (uv run --with fonttools scripts/generate-brand.py ...)"
        )
    font = TTFont(font_path)
    glyphs, cmap, metrics = font.getGlyphSet(), font.getBestCmap(), font["hmtx"]
    tracking = WORDMARK_TRACKING * font["head"].unitsPerEm
    path, bounds, x = SVGPathPen(glyphs), BoundsPen(glyphs), 0.0
    for char in WORDMARK_TEXT:
        name = cmap[ord(char)]
        flip = (1, 0, 0, -1, x, 0)
        glyphs[name].draw(TransformPen(path, flip))
        glyphs[name].draw(TransformPen(bounds, flip))
        x += metrics[name][0] + tracking
    x0, y0, x1, y1 = bounds.bounds
    return path.getCommands(), f"{num(x0)} {num(y0)} {num(x1 - x0)} {num(y1 - y0)}"


def read_wordmark():
    text = (BRAND / "flow-wordmark.svg").read_text()
    view_box = re.search(r'viewBox="([^"]+)"', text).group(1)
    return re.search(r' d="([^"]+)"', text).group(1), view_box


# Assets ----------------------------------------------------------------------------------------


def icon_layers():
    """Icon Composer layers: separate so the system lights the bars and the dot individually."""
    k, ox, oy = ICON_SCALE, ICON_X, ICON_Y
    return {
        "bars.svg": svg(1024, 1024, bars(LIGHT, k, ox, oy)),
        "dot.svg": svg(1024, 1024, dot(SIGNAL, k, ox, oy)),
    }


def srgb(hex_color):
    r, g, b = (int(hex_color[i : i + 2], 16) / 255 for i in (1, 3, 5))
    return f"srgb:{r:.5f},{g:.5f},{b:.5f},1.00000"


def icon_json():
    return {
        "fill": {"linear-gradient": [srgb(TILE_TOP), srgb(TILE_BOTTOM)]},
        "groups": [
            {
                "layers": [
                    {"image-name": "dot.svg", "name": "Dot"},
                    {"image-name": "bars.svg", "name": "Bars"},
                ],
                "name": "Mark",
                "shadow": {"kind": "neutral", "opacity": 0.5},
                "translucency": {"enabled": False, "value": 0.5},
            }
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }


FLAT_ICON_DEFS = f"""
    <linearGradient id="tile" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{TILE_TOP}"/><stop offset="1" stop-color="{TILE_BOTTOM}"/></linearGradient>
    <linearGradient id="rim" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="0.22"/><stop offset="0.5" stop-color="#fff" stop-opacity="0.04"/><stop offset="1" stop-color="#fff" stop-opacity="0.08"/></linearGradient>
    <radialGradient id="ember" cx="0.5" cy="0.5" r="0.5"><stop offset="0" stop-color="{SIGNAL}" stop-opacity="0.35"/><stop offset="1" stop-color="{SIGNAL}" stop-opacity="0"/></radialGradient>
    <clipPath id="tile-clip"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath>
    <filter id="blur" color-interpolation-filters="sRGB"><feGaussianBlur stdDeviation="12"/></filter>
    <filter id="dither" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB"><feTurbulence type="fractalNoise" baseFrequency="1.2" seed="3" stitchTiles="stitch"/><feColorMatrix values="0 0 0 0 1  0 0 0 0 1  0 0 0 0 1  0 0 0 0.06 0"/></filter>"""


def flat_icon_body():
    """Pre-Liquid Glass rendering for the website, DMG, and docs: 824 tile on the macOS 1024 grid."""
    k, ox, oy = ICON_SCALE, ICON_X, ICON_Y
    cx, cy = ox + (DOT[0] + 12) * k, oy + (DOT[1] + 12) * k
    # The shadow is its own layer: rsvg quantizes dark gradients inside a filtered group.
    return f"""<rect x="100" y="110" width="824" height="824" rx="185" fill="#000" fill-opacity="0.35" filter="url(#blur)"/>
  <rect x="100" y="100" width="824" height="824" rx="185" fill="url(#tile)"/>
  <rect x="100" y="100" width="824" height="824" filter="url(#dither)" clip-path="url(#tile-clip)"/>
  <rect x="101" y="101" width="822" height="822" rx="184" fill="none" stroke="url(#rim)" stroke-width="2"/>
  <g transform="translate(100 100) scale({num(824 / 1024)})">
    <circle cx="{num(cx)}" cy="{num(cy)}" r="150" fill="url(#ember)"/>
    {bars(LIGHT, k, ox, oy)}{dot(SIGNAL, k, ox, oy)}
  </g>"""


def lockup(wordmark, fg, x=0, y=0):
    """Mark 96 high; the wordmark ascender is centered on it."""
    d, view_box = wordmark
    ascender = float(view_box.split()[1])  # negative: the baseline is y = 0
    scale = 0.040
    baseline = y + 48 - ascender * scale / 2
    return (
        f'<svg x="{x}" y="{y}" width="96" height="96" viewBox="12 12 176 176">{mark(fg)}</svg>'
        f'<g transform="translate({x + 128} {num(baseline)}) scale({scale})"><path fill="{fg}" d="{d}"/></g>'
    )


def sheet(wordmark):
    label = "#6e6b66"

    def panel(index, x, y, title, inner, note="", bg="url(#glow)"):
        return f"""<g transform="translate({x} {y})">
    <rect width="480" height="416" rx="18" fill="{bg}"/>
    <text x="24" y="38" class="mono label" fill="{label}">{index:02d}</text>
    <text x="456" y="38" class="mono label" fill="{label}" text-anchor="end">{title}</text>
    {inner}
    <text x="24" y="392" class="mono label" fill="{label}">{note}</text>
  </g>"""

    grid = "".join(
        f'<line x1="{x}" y1="-10" x2="{x}" y2="210"/>'
        for x, _, _ in BARS + [(*DOT, 0)]
        for x in (x, x + 24)
    )
    trace, (apex_x, apex_y) = envelope()
    construction = f"""<svg x="110" y="78" width="260" height="260" viewBox="-10 -10 220 220">
      <g stroke="{LIGHT}" stroke-opacity="0.12" stroke-width="0.8">{grid}<line x1="-10" y1="100" x2="210" y2="100"/></g>
      {mark()}
      <path d="{trace}" fill="none" stroke="{TRACE}" stroke-width="1.2" stroke-dasharray="4 3"/>
      <circle cx="{num(apex_x)}" cy="{num(apex_y)}" r="3" fill="{TRACE}"/>
    </svg>
    <text x="240" y="366" class="mono label" fill="{TRACE}" text-anchor="middle">PITCH 38 · BAR 24 · STEP −38 · 53°</text>"""

    def mini(x, y, size, small):
        inner = (
            f'<svg x="{size * 0.22}" y="{size * 0.22}" width="{size * 0.56}" height="{size * 0.56}" viewBox="-0.5 0 16 16">{mark_small()}</svg>'
            if small
            else f'<svg x="{size * 0.22}" y="{size * 0.22}" width="{size * 0.56}" height="{size * 0.56}" viewBox="-4 0 200 200">{mark()}</svg>'
        )
        return f'<g transform="translate({x} {y})"><rect width="{size}" height="{size}" rx="{size * 0.225}" fill="url(#tile)" stroke="#fff" stroke-opacity="0.08"/>{inner}</g>'

    ladder = (
        mini(36, 120, 128, False)
        + mini(196, 152, 64, False)
        + mini(292, 168, 32, True)
        + mini(356, 176, 16, True)
        + "".join(
            f'<text x="{x}" y="300" class="mono label" fill="{label}" text-anchor="middle">{t}</text>'
            for x, t in [(100, "128"), (228, "64"), (308, "32"), (364, "16")]
        )
        + f'<text x="308" y="324" class="mono label" fill="{TRACE}" text-anchor="middle">SMALL CUT</text>'
    )

    def state(x, body, name, active=False):
        return (
            f'<svg x="{x}" y="128" width="112" height="112" viewBox="0 0 200 200">{body}</svg>'
            f'<text x="{x + 56}" y="290" class="mono label" fill="{SIGNAL if active else label}" text-anchor="middle">{name}</text>'
        )

    states = (
        state(28, mark(), "PLAYING", True)
        + state(184, paused(), "PAUSED")
        + state(340, buffering(), "BUFFERING")
    )
    flat = f'<svg x="100" y="56" width="280" height="280" viewBox="0 0 1024 1024">{flat_icon_body()}</svg>'

    defs = (
        FLAT_ICON_DEFS
        + f"""
    <style>.mono {{ font-family: 'SF Mono', Menlo, monospace; }} .label {{ font-size: 12px; letter-spacing: 1.6px; }}</style>
    <radialGradient id="glow" cx="50%" cy="42%" r="65%"><stop offset="0" stop-color="#1a1918"/><stop offset="1" stop-color="{INK}"/></radialGradient>
    <filter id="grain" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB"><feTurbulence type="fractalNoise" baseFrequency="0.9" numOctaves="2" seed="7" stitchTiles="stitch"/><feColorMatrix values="0 0 0 0 1  0 0 0 0 1  0 0 0 0 1  0 0 0 0.05 0"/></filter>"""
    )

    xs, ys = (48, 560, 1072), (48, 496)
    body = f"""<rect width="1600" height="1000" fill="#18181a"/>
  {panel(1, xs[0], ys[0], "CONSTRUCTION", construction)}
  {panel(2, xs[1], ys[0], "APP ICON · 1024", flat, "MACOS ICON GRID · 824 TILE")}
  {panel(3, xs[2], ys[0], "SIZE LADDER", ladder, "32 / 16 USE THE PIXEL-ALIGNED CUT")}
  {panel(4, xs[0], ys[1], "LOCKUP · DARK", lockup(wordmark, LIGHT, 72, 160), "WORDMARK · INTER DISPLAY SEMIBOLD, OUTLINED")}
  {panel(5, xs[1], ys[1], "LOCKUP · LIGHT", lockup(wordmark, INK, 72, 160), "ON LIGHT, BARS TURN INK", LIGHT)}
  {panel(6, xs[2], ys[1], "MARK AS STATE", states, "THE MARK IS THE PLAYER STATE")}
  <text x="48" y="962" class="mono label" fill="{label}">FLOW — MARK</text>
  <text x="1552" y="962" class="mono label" fill="{label}" text-anchor="end">INK {INK.upper()} · LIGHT {LIGHT.upper()} · SIGNAL {SIGNAL.upper()} · TRACE {TRACE.upper()}</text>
  <rect width="1600" height="1000" filter="url(#grain)"/>"""
    return svg(1600, 1000, body, defs)


# Website ---------------------------------------------------------------------------------------

# The og.png title follows the site header ("Flow") until the wordmark case is settled.
OG_TITLE = "Flow"
OG_FEATURES = "ZERO-COPY · METAL 4 · FRAME GRAPH"


def site_tagline(locale):
    """A tagline of website/src/lib/site.ts, so the images and the site never disagree."""
    text = (ROOT / "website/src/lib/site.ts").read_text()
    return re.search(rf'^    "?{locale}"?: "([^"]+)",$', text, re.MULTILINE).group(1)


def mark_json():
    """Geometry for the website's Mark and SignalPath (website/src/components/site/logo.tsx, home/signal-path.tsx)."""
    rect = lambda x, y, h: {"x": x, "y": y, "width": 24, "height": h}
    trace, (apex_x, apex_y) = envelope()
    data = {
        "viewBox": "12 12 176 176",
        "radius": 12,
        "bars": [rect(*bar) for bar in BARS],
        "dot": rect(*DOT, 24),
        "envelope": {"d": trace, "apex": {"x": json.loads(num(apex_x)), "y": json.loads(num(apex_y))}},
    }
    return json.dumps(data, indent=2) + "\n"


def favicon():
    # Ink bars on light browser chrome, light bars on dark.
    style = f"<style>g{{fill:{INK}}}@media (prefers-color-scheme:dark){{g{{fill:{LIGHT}}}}}</style>"
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="-4 0 200 200">{style}<g>{bars(None)}</g>{dot()}</svg>\n'


def apple_touch_icon():
    """Full bleed and opaque: iOS rounds the corners itself. Same placement as the App icon."""
    k, ox, oy = ICON_SCALE, ICON_X, ICON_Y
    defs = f'<linearGradient id="tile" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{TILE_TOP}"/><stop offset="1" stop-color="{TILE_BOTTOM}"/></linearGradient>'
    body = f'<rect width="1024" height="1024" fill="url(#tile)"/>{bars(LIGHT, k, ox, oy)}{dot(SIGNAL, k, ox, oy)}'
    return svg(180, 180, body, defs, "0 0 1024 1024")


# Preview: 24 frames (one second at 24 fps) on the mark's pitch; the last four are the mark itself.
PREVIEW_FRAMES = 24
PREVIEW_THEMES = {
    "dark": {"bg": INK, "fg": LIGHT, "muted": "#6e6b66"},
    "light": {"bg": LIGHT, "fg": INK, "muted": "#8c877e"},
}


def preview(width, height, theme, tagline):
    """og.png and the README header. Text needs Inter Display, Inter, and PingFang TC installed."""
    fg, muted = PREVIEW_THEMES[theme]["fg"], PREVIEW_THEMES[theme]["muted"]
    pitch, bar, tall = 38, 24, 176
    title_size, tagline_size, hair = 104, 30, 1
    cap = 0.727 * title_size  # Inter Display cap height
    # Vertical rhythm: title, tagline, stream, ruler, timecode; centered as one block.
    gaps = (60, 66, 22, 30)
    ghosts = PREVIEW_FRAMES - len(BARS)
    span = ghosts * pitch - 12 + envelope()[1][0]  # first bar to the envelope apex
    left = (width - span) / 2
    right = width - left
    cap_top = round((height - (cap + sum(gaps) + tall)) / 2)
    title_y = cap_top + cap
    tagline_y = title_y + gaps[0]
    top = tagline_y + gaps[1]
    axis = top + tall / 2
    ruler = top + tall + gaps[2]
    ox, oy = left + ghosts * pitch - 12, top - 12  # mark coordinates
    trace, (apex_x, apex_y) = envelope(ox, oy)

    def at(i):
        return left + i * pitch

    # Frames before the mark are traced, not filled; they fade in toward it.
    outlines = "".join(
        f'<rect x="{num(at(i) + hair / 2)}" y="{num(top + hair / 2)}" width="{bar - hair}" height="{tall - hair}" '
        f'rx="{num((bar - hair) / 2)}" stroke-opacity="{num(0.08 + 0.42 * ((i + 1) / ghosts) ** 1.6)}"/>'
        for i in range(ghosts)
    )
    ticks = "".join(
        f'<path d="M{num(at(i) + bar / 2)} {num(ruler)}v{10 if i % 6 == 0 else 5}"/>'
        for i in range(PREVIEW_FRAMES + 1)
    )
    label = f'font-family="Inter" font-size="12" letter-spacing="1.8" fill="{muted}"'
    body = f"""<rect width="{width}" height="{height}" fill="{PREVIEW_THEMES[theme]["bg"]}"/>
  <text x="{num(left - 0.04 * title_size)}" y="{num(title_y)}" font-family="Inter Display" font-weight="600" font-size="{title_size}" letter-spacing="-3" fill="{fg}">{OG_TITLE}</text>
  <text x="{num(left - 1)}" y="{num(tagline_y)}" font-family="Inter, PingFang TC" font-size="{tagline_size}" fill="{fg}" fill-opacity="0.72">{tagline}</text>
  <text x="{num(right)}" y="{num(cap_top + 8.7)}" {label} text-anchor="end">{OG_FEATURES}</text>
  <path d="M{num(left)} {num(axis)}H{num(apex_x)}" stroke="{fg}" stroke-opacity="0.14"/>
  <g fill="none" stroke="{fg}">{outlines}</g>
  {bars(fg, 1, ox, oy)}{dot(SIGNAL, 1, ox, oy)}
  <path d="{trace}" fill="none" stroke="{TRACE}" stroke-width="1.2" stroke-dasharray="4 3"/>
  <circle cx="{num(apex_x)}" cy="{num(apex_y)}" r="2.6" fill="{TRACE}"/>
  <g stroke="{muted}">{ticks}</g>
  <text x="{num(left)}" y="{num(ruler + gaps[3])}" {label}>00:00:00:00</text>
  <text x="{num(right)}" y="{num(ruler + gaps[3])}" {label} text-anchor="end">00:00:01:00</text>"""
    return svg(width, height, body)


def render_png(source, path, zoom=1):
    with tempfile.NamedTemporaryFile("w", suffix=".svg") as file:
        file.write(source)
        file.flush()
        subprocess.run(
            ["rsvg-convert", "-z", str(zoom), file.name, "-o", path], check=True
        )
    print(f"wrote {path.relative_to(ROOT)}", file=sys.stderr)


# Main ------------------------------------------------------------------------------------------


def check_tools():
    if not shutil.which("rsvg-convert"):
        sys.exit("generate-brand: rsvg-convert not found (brew install librsvg)")
    if not shutil.which("svgo"):
        sys.exit("generate-brand: svgo not found (brew install svgo)")
    pinned = re.search(r"^svgo (\S+)", (ROOT / ".tool-versions").read_text(), re.MULTILINE)
    actual = subprocess.run(
        ["svgo", "--version"], capture_output=True, text=True, check=True
    ).stdout.strip()
    if pinned and actual != pinned.group(1):
        print(
            f"generate-brand: warning: svgo {actual}, .tool-versions pins {pinned.group(1)}",
            file=sys.stderr,
        )


def optimize(paths):
    # preset-default; SVGO 4 keeps viewBox and width/height.
    subprocess.run(["svgo", "--quiet", "--multipass", *paths], cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument(
        "--wordmark", metavar="FONT", help="re-outline the wordmark from this font file"
    )
    parser.add_argument(
        "--png", metavar="DIR", help="also render PNG previews of brand/ into DIR"
    )
    args = parser.parse_args()
    check_tools()

    if args.wordmark:
        d, view_box = outline_wordmark(args.wordmark)
        (BRAND / "flow-wordmark.svg").write_text(
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view_box}">\n  <path fill="{INK}" d="{d}"/>\n</svg>\n'
        )
        optimize([BRAND / "flow-wordmark.svg"])
    wordmark = read_wordmark()

    outputs = {
        BRAND / "flow-mark.svg": svg(200, 200, mark()),
        BRAND / "flow-mark-small.svg": svg(16, 16, mark_small()),
        BRAND / "flow-appicon.svg": svg(1024, 1024, flat_icon_body(), FLAT_ICON_DEFS),
        BRAND / "flow-lockup.svg": svg(288, 96, lockup(wordmark, LIGHT)),
        BRAND / "flow-lockup-ink.svg": svg(288, 96, lockup(wordmark, INK)),
        BRAND / "flow-sheet.svg": sheet(wordmark),
        BRAND / "flow-mark.json": mark_json(),
        ICON / "icon.json": json.dumps(icon_json(), indent=2) + "\n",
        PUBLIC / "favicon.svg": favicon(),
    }
    outputs.update(
        {ICON / "Assets" / name: content for name, content in icon_layers().items()}
    )

    if ICON.exists():
        shutil.rmtree(ICON)
    for path, content in outputs.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        print(f"wrote {path.relative_to(ROOT)}", file=sys.stderr)
    # Not favicon.svg: SVGO inlines its light fill as a style attribute, which beats the dark media query.
    optimize(
        [path for path in outputs if path.suffix == ".svg" and path.parent != PUBLIC]
    )
    render_png(apple_touch_icon(), PUBLIC / "apple-touch-icon.png")
    for locale, name in {"en": "og.png", "zh-TW": "og-zh-TW.png"}.items():
        render_png(preview(1200, 630, "dark", site_tagline(locale)), PUBLIC / name)
    # README header at GitHub's social preview size, 2x for Retina; the README is in English.
    for theme in PREVIEW_THEMES:
        source = preview(1280, 640, theme, site_tagline("en"))
        render_png(source, BRAND / f"flow-readme-{theme}.png", 2)

    if args.png:
        out = Path(args.png)
        out.mkdir(parents=True, exist_ok=True)
        for path in sorted(BRAND.glob("*.svg")):
            subprocess.run(
                ["rsvg-convert", "-z", "2", path, "-o", out / f"{path.stem}.png"],
                check=True,
            )
        print(f"rendered PNG previews into {out}", file=sys.stderr)


if __name__ == "__main__":
    main()
