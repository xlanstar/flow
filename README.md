<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="brand/flow-readme-dark.png">
  <img src="brand/flow-readme-light.png" alt="Flow: a native macOS video player built for Apple Silicon">
</picture>

<br><br>

[![Release](https://img.shields.io/github/v/release/xlanstar/flow?style=flat-square&label=release&labelColor=0B0B0C&color=FF5A1F)](https://github.com/xlanstar/flow/releases/latest)
[![Check](https://img.shields.io/github/actions/workflow/status/xlanstar/flow/check.yml?branch=main&style=flat-square&label=check&labelColor=0B0B0C)](https://github.com/xlanstar/flow/actions/workflows/check.yml)
[![License](https://img.shields.io/github/license/xlanstar/flow?style=flat-square&label=license&labelColor=0B0B0C&color=6E6B66)](LICENSE)

[Website](https://flow.lanstar.dev) · [Install](#install) · [Getting started](docs/getting-started.md) · [Modules](https://flow.lanstar.dev/modules) · [Changelog](CHANGELOG.md)

</div>

## Features

- **Plays most things**: MP4, MKV, WebM, MPEG-TS and more, decoded in hardware where the chip can. See [supported formats](docs/codecs.md).
- **From anywhere**: local files, HTTP, HLS, SMB and WebDAV.
- **HDR**: HDR10 and HLG on EDR displays, with a choice of tone mapping.
- **Your own pipeline**: run mpv GLSL shaders, Metal shaders, VapourSynth scripts and SVP, and adjust them while the video plays.
- **Modules**: install [Community Modules](https://flow.lanstar.dev/modules) such as Anime4K and ArtCNN, or [write one](docs/module-sdk.md) in Swift, Rust, C or C++.
- **Scriptable**: the [`flow`](docs/cli.md) command, mpv-style [`input.conf`](docs/settings.md#inputconf), and an [MCP server](docs/mcp.md) for AI agents.
- **Picks up where you left off**: Flow remembers each file's position and adjustments.

## How it works

- **Zero-copy.** Hardware-decoded frames reach the display as IOSurfaces, without a copy on the CPU. [Checks](docs/benchmark.md#zero-copy) keep it that way.
- **One GPU pass.** The [Display Graph](docs/architecture/rendering.md#display-graph) fuses its built-in steps, from scaling and color to subtitles and dithering, into a single Metal 4 compute pass.
- **Everything is a module.** The core defines the interfaces and the control plane. Decoders, renderers and outputs are [replaceable modules](docs/architecture/modules.md).
- **Measured.** Benchmarks gate instructions, allocations and binary size against [baselines](docs/benchmark.md#baseline-and-gates).

Playing a 4K HEVC HDR10 60 fps video on an M4 Max:

|                        |    Flow |    IINA |       mpv |     VLC |
| ---------------------- | ------: | ------: | --------: | ------: |
| CPU power              |   13 mW |   52 mW |    128 mW |   56 mW |
| Instructions per frame |  3.16 M |  12.4 M |    13.9 M |  9.32 M |
| GPU, with WindowServer |   12.3% |   27.4% |     35.8% |   7.44% |
| Memory                 | 279 MiB | 878 MiB | 1,120 MiB | 390 MiB |

Versions, more clips and the method are in the [comparison](docs/compete.md).

## Install

Requires macOS 26 or later on Apple Silicon.

```sh
brew install --cask xlanstar/tap/flow
```

Or download the `.dmg` from [Releases](../../releases/latest). To run VapourSynth scripts, also `brew install vapoursynth`; the Cask already does.

> [!NOTE]
> Keep `--cask`: Homebrew has an unrelated formula named `flow`.

See [installation](docs/installation.md) for updating and uninstalling.

## Development

Requires Xcode (see [`.xcode-version`](.xcode-version)), its Metal Toolchain, and `brew install xcodegen meson ninja cmake`.

```sh
# Build the C libraries into Vendor/, once
for lib in ffmpeg libass dav1d glslang libsmb2; do scripts/build-$lib.sh; done

scripts/generate-project.sh  # generate Flow.xcodeproj; run the FlowMac scheme
scripts/build.sh             # build build/release/Flow.app
scripts/test.sh              # test every package
prek run --all-files         # format, lint and boundary checks
```

More in the docs: [architecture](docs/architecture.md) · [module development](docs/module-sdk.md) · [benchmark](docs/benchmark.md) · [requirements](docs/requirements.md) · [project rules](AGENTS.md)

## License

[Apache-2.0](LICENSE). Third-party licenses are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
