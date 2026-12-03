#!/usr/bin/env python3
"""Renders the user shader goldens with mpv (docs/architecture/modules.md#usershaders).

Each case of cases.json in Packages/Composition/Tests/FlowCompositionTests/ShaderGoldens/ is clip.mp4's first frame
through mpv's gpu-next with the case's shaders and options, as <id>.png. UserShaderGoldenTests draws the same frame
through Flow and compares. mpv's settings leave only the shaders to compare: bilinear scalers in the source's light
(or the case's `scale` in its `light`), no dithering, debanding, or peak detection, and a screenshot of the video at its
size in the source's colors.

  scripts/make-shader-goldens.py [--force] [--filter REGEX]
  scripts/make-shader-goldens.py --popular DIR [--filter REGEX]

--force makes clip.mp4 again too. --popular downloads well-known mpv shaders into DIR (not committed) and renders
their references there; `FLOW_POPULAR_SHADERS=DIR scripts/test.sh Packages/Composition` compares them.
Needs mpv and ffmpeg (Homebrew); mpv opens a window briefly for each case.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GOLDENS = ROOT / "Packages/Composition/Tests/FlowCompositionTests/ShaderGoldens"

# A 4:2:0 frame both players decode to the same samples: lossless H.264, BT.709 limited range, left chroma siting.
CLIP_FILTER = "testsrc2=size=160x96:rate=24:duration=0.125"
CLIP_ARGUMENTS = [
    "-pix_fmt", "yuv420p", "-c:v", "libx264", "-qp", "0", "-preset", "veryslow",
    "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv",
    "-chroma_sample_location", "left",
]

MPV_ARGUMENTS = [
    "--no-config", "--really-quiet", "--pause", "--start=0", "--audio=no", "--vo=gpu-next",
    "--scale=bilinear", "--cscale=bilinear", "--dscale=bilinear", "--correct-downscaling=no",
    "--linear-downscaling=no", "--sigmoid-upscaling=no", "--dither-depth=no", "--deband=no", "--hdr-compute-peak=no",
    "--screenshot-format=png", "--screenshot-high-bit-depth=no", "--screenshot-tag-colorspace=no",
]

# A case with an `output` size takes the window instead, that size in pixels, in the source's colors without the OSD.
WINDOW_ARGUMENTS = ["--osc=no", "--osd-level=0", "--target-prim=bt.709", "--target-trc=bt.1886", "--target-colorspace-hint=no"]

# A case's `scale` (Flow's `render.scale`, a scaler of FlowEffects) and `light` (`render.scale-light`) as mpv's options.
# gpu-next upscales in linear light only through a sigmoid, which --linear-upscaling enables.
SCALE_LIGHT = {
    "gamma": [],
    "sigmoid": ["--linear-upscaling=yes", "--sigmoid-upscaling=yes"],
}

# Takes a screenshot of the video once the first frame is shown, then quits.
SHOT_SCRIPT = """
local out = mp.get_opt("golden-out")
local mode = mp.get_opt("golden-mode")
mp.register_event("playback-restart", function()
    mp.add_timeout(0.2, function()
        mp.commandv("screenshot-to-file", out, mode)
        mp.command("quit")
    end)
end)
"""

# Well-known mpv shaders at pinned revisions; licenses allow use in tests, none is committed.
POPULAR = {
    "fsrcnnx-8": (
        "https://github.com/igv/FSRCNN-TensorFlow/releases/download/1.1/FSRCNNX_x2_8-0-4-1.glsl",
        "LGPL-3.0-or-later",
    ),
    "ravu-lite-r3": (
        "https://raw.githubusercontent.com/bjin/mpv-prescalers/b3f0a59d68f33b7162051ea5970a5169558f0ea2/ravu-lite-r3.hook",
        "LGPL-3.0-or-later",
    ),
    "ravu-zoom-r3": (
        "https://raw.githubusercontent.com/bjin/mpv-prescalers/b3f0a59d68f33b7162051ea5970a5169558f0ea2/ravu-zoom-r3.hook",
        "LGPL-3.0-or-later",
    ),
    "anime4k-restore-cnn-m": (
        "https://raw.githubusercontent.com/bloc97/Anime4K/v4.0.1/glsl/Restore/Anime4K_Restore_CNN_M.glsl",
        "MIT",
    ),
    "anime4k-upscale-cnn-x2-s": (
        "https://raw.githubusercontent.com/bloc97/Anime4K/v4.0.1/glsl/Upscale/Anime4K_Upscale_CNN_x2_S.glsl",
        "MIT",
    ),
    "krig-bilateral": (
        "https://gist.githubusercontent.com/igv/a015fc885d5c22e6891820ad89555637/raw/038064821c5f768dfc6c00261535018d5932cdd5/KrigBilateral.glsl",
        "LGPL-3.0-or-later",
    ),
    "ssim-super-res": (
        "https://gist.githubusercontent.com/igv/2364ffa6e81540f29cb7ab4c9bc05b6b/raw/15d93440d0a24fc4b8770070be6a9fa2af6f200b/SSimSuperRes.glsl",
        "LGPL-3.0-or-later",
    ),
    "artcnn-c4f16": (
        "https://raw.githubusercontent.com/Artoriuz/ArtCNN/0837e5326e710f49e2ab0a8d995da0708047442e/GLSL/ArtCNN_C4F16.glsl",
        "MIT",
    ),
}


def run(arguments):
    result = subprocess.run(arguments, capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"{arguments[0]} failed ({result.returncode}): {result.stderr.strip()}")


def make_clip(path):
    run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", CLIP_FILTER, *CLIP_ARGUMENTS, str(path)])


def option_value(value):
    return f"{value:g}" if isinstance(value, float) else str(value)


def scale_arguments(scale, light):
    if not scale:
        return []
    if (light or "gamma") not in SCALE_LIGHT:
        sys.exit(f"light {light} has no gpu-next equivalent; use {' or '.join(SCALE_LIGHT)}")
    name = scale.replace("-", "_")
    return [f"--scale={name}", f"--dscale={name}", *SCALE_LIGHT[light or "gamma"]]


def render(clip, shaders, options, out, script, output=None, scale=None, light=None):
    arguments = ["mpv", *MPV_ARGUMENTS, *scale_arguments(scale, light), f"--script={script}"]
    if output:
        arguments += [*WINDOW_ARGUMENTS, f"--geometry={output[0]}x{output[1]}", f"--script-opts=golden-out={out},golden-mode=window"]
    else:
        arguments.append(f"--script-opts=golden-out={out},golden-mode=video")
    if shaders:
        arguments.append("--glsl-shaders=" + ":".join(str(shader) for shader in shaders))
    if options:
        arguments.append("--glsl-shader-opts=" + ",".join(f"{key}={option_value(value)}" for key, value in options.items()))
    # mpv now and then quits before its screenshot.
    for _ in range(3):
        out.unlink(missing_ok=True)
        run([*arguments, str(clip)])
        if out.exists():
            return
    sys.exit(f"mpv wrote no {out.name}")


def goldens(arguments, script):
    clip = GOLDENS / "clip.mp4"
    if arguments.force or not clip.exists():
        make_clip(clip)
    cases = json.loads((GOLDENS / "cases.json").read_text())
    for case in cases:
        if arguments.filter and not re.search(arguments.filter, case["id"]):
            continue
        shaders = [GOLDENS / name for name in case.get("shaders", [])]
        out = GOLDENS / f"{case['id']}.png"
        render(clip, shaders, case.get("options", {}), out, script, case.get("output"), case.get("scale"), case.get("light"))
        print(f"{case['id']}.png")


def popular(arguments, script):
    directory = Path(arguments.popular).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    clip = directory / "clip.mp4"
    shutil.copyfile(GOLDENS / "clip.mp4", clip)
    cases = []
    for name, (url, license_name) in POPULAR.items():
        if arguments.filter and not re.search(arguments.filter, name):
            continue
        shader = directory / f"{name}.glsl"
        if not shader.exists():
            with urllib.request.urlopen(url, timeout=30) as response:
                shader.write_bytes(response.read())
        # Twice the clip's size: most are upscalers, which only run when the output is larger.
        output = [320, 192]
        render(clip, [shader], {}, directory / f"{name}.png", script, output)
        cases.append({"id": name, "shaders": [shader.name], "output": output, "license": license_name, "url": url})
        print(f"{name}.png ({license_name})")
    (directory / "cases.json").write_text(json.dumps(cases, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--force", action="store_true", help="make clip.mp4 again too")
    parser.add_argument("--filter", help="only cases whose id matches")
    parser.add_argument("--popular", metavar="DIR", help="render well-known shaders into DIR instead")
    arguments = parser.parse_args()
    for tool in ("mpv", "ffmpeg"):
        if shutil.which(tool) is None:
            sys.exit(f"{tool} not found; brew install {tool}")
    with tempfile.TemporaryDirectory() as temporary:
        script = Path(temporary) / "shot.lua"
        script.write_text(SHOT_SCRIPT)
        if arguments.popular:
            popular(arguments, script)
        else:
            goldens(arguments, script)


if __name__ == "__main__":
    main()
