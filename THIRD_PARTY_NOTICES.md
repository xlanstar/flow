# Third-Party Notices

Flow is licensed under [Apache-2.0](LICENSE). The following third-party components are distributed with the app.

## Bundled Components

| Component | Module       | License                                           | Linking | Upstream                             |
| --------- | ------------ | ------------------------------------------------- | ------- | ------------------------------------ |
| FFmpeg    | `FlowFFmpeg`, `FlowVideoToolbox` | LGPL-2.1-or-later                                 | Dynamic | https://ffmpeg.org                   |
| libass    | `FlowLibass` | ISC                                               | Static  | https://github.com/libass/libass     |
| FreeType  | `FlowLibass` | FTL (chosen of FTL or GPL-2.0)                    | Static  | https://freetype.org                 |
| HarfBuzz  | `FlowLibass` | MIT (Old MIT; Universal Shaping Engine data: MIT) | Static  | https://github.com/harfbuzz/harfbuzz |
| FriBidi   | `FlowLibass` | LGPL-2.1-or-later                                 | Dynamic | https://github.com/fribidi/fribidi   |
| dav1d     | `FlowDav1d`  | BSD-2-Clause                                      | Static  | https://code.videolan.org/videolan/dav1d |
| glslang   | `FlowGLSL`   | BSD-3-Clause AND BSD-2-Clause AND MIT-Khronos-old AND AML-glslang AND Apache-2.0 AND GPL-3.0-or-later WITH Bison-exception-2.2 | Static | https://github.com/KhronosGroup/glslang |
| SPIRV-Cross | `FlowGLSL` | Apache-2.0 OR MIT (SPIR-V headers: MIT-Khronos-old) | Static  | https://github.com/KhronosGroup/SPIRV-Cross |
| libsmb2   | `FlowNetwork` | LGPL-2.1-or-later (library only)                 | Dynamic | https://github.com/sahlberg/libsmb2  |

- FFmpeg: `FlowFFmpeg` links libavformat, libavcodec, libavutil, and libswresample, each a dynamic framework; `FlowVideoToolbox` links libavcodec (for its H.264 / HEVC parsers) and the libraries it needs. `Vendor/Package.swift` declares the frameworks for both. `scripts/build-ffmpeg.sh` pins the version and keeps the source tarball and `BUILD_CONFIG.txt` in `Vendor/.work/`; license texts go to `Vendor/Licenses/FFmpeg/`. Each library exports only the symbols Flow (`scripts/ffmpeg-symbols.txt`) and the other FFmpeg libraries use; a replacement with FFmpeg's default exports is a superset and still loads. The LGPL grants no codec patent license; the AC-3, E-AC-3, DTS, and TrueHD decoders are FFmpeg's own. `scripts/build-ffmpeg.sh` applies `scripts/ffmpeg-hls.patch` to `libavformat/hls.c` (so its hls demuxer accepts `http`, `https`, and `file` URLs that FlowFFmpeg opens itself); the patched file carries a notice of the change and its date, and the patch ships in the source at each release's tag.
- libass, FreeType, HarfBuzz, FriBidi: `scripts/build-libass.sh` pins the versions and SHA-256 of each source tarball, kept in `Vendor/.work/`. libass, FreeType, and HarfBuzz are merged into one static library; FriBidi is a dynamic framework with its `BUILD_CONFIG.txt`. License texts go to `Vendor/Licenses/<library>/`.
- dav1d: `scripts/build-dav1d.sh` pins the version and SHA-256 of the source tarball, kept in `Vendor/.work/`, and builds a static library; the license text goes to `Vendor/Licenses/dav1d/`. Its BSD license grants no codec patent license; AV1 is offered royalty-free under the Alliance for Open Media Patent License.
- glslang: compiled sources are BSD-3-Clause except the C interface (BSD-2-Clause), the preprocessor (also the NVIDIA 2002 license, AML-glslang), the SPIR-V headers (MIT-Khronos-old), `hex_float.h` and `bitutils.h` (Apache-2.0), and the Bison-generated parser `glslang_tab.cpp` (GPL-3.0-or-later WITH Bison-exception-2.2), which is always built. The Bison exception permits distributing it under any terms in a work that is not a parser generator. Built without HLSL, SPIRV-Tools (`ENABLE_OPT=OFF`), binaries, or tests; upstream `LICENSE.txt` and `LICENSES/` go to `Vendor/Licenses/glslang/`.
- SPIRV-Cross: core, GLSL and MSL backends, and C API only; upstream `LICENSE` and `LICENSES/` go to `Vendor/Licenses/SPIRV-Cross/`. Neither project has a NOTICE file.
- libsmb2: `scripts/build-libsmb2.sh` pins the version and SHA-256 of the source tarball and keeps it and `BUILD_CONFIG.txt` in `Vendor/.work/`, and builds the library (`lib/`, `include/`; LGPL-2.1-or-later) as the dynamic framework `smb2.framework`, without Kerberos, utilities, or examples; the libdcerpc directory (BSD-2-Clause) is not built. `COPYING` and `LICENCE-LGPL-2.1.txt` go to `Vendor/Licenses/libsmb2/`.
- glslang, SPIRV-Cross: `scripts/build-glslang.sh` pins the versions and SHA-256 of each source tarball, kept in `Vendor/.work/`, and builds each as a static library with hidden symbols (Homebrew's VapourSynth plugins may load another glslang into the process). `FlowUserShaders` links them into the app through `FlowGLSL`.

Full license texts and this file are bundled in `Contents/Resources/Licenses/`, checked against their sources by `scripts/check-licenses.sh` in every `scripts/build.sh`, and shown in Flow › About Flow, which links to the release with the LGPL source.

## Planned (Not Yet Bundled)

Listed so their terms are settled before adoption; none ships today.

| Component   | Module            | License                                             | Linking | Upstream                                    |
| ----------- | ----------------- | --------------------------------------------------- | ------- | ------------------------------------------- |
| libdovi     | `FlowDolbyVision` | MIT (Rust dependencies: MIT/Apache-2.0)             | Static  | https://github.com/quietvoid/dovi_tool      |

## Not Bundled

- VapourSynth (LGPL-2.1-or-later), its Python, and its plugins: installed by the user with Homebrew; the Cask depends on the `vapoursynth` formula, so Homebrew installs it with Flow, and DMG users run `brew install vapoursynth`. `FlowVapourSynth` loads `libvsscript` from that install with `dlopen` at the first script it runs, neither linking nor shipping it. The `VapourSynth4.h` and `VSScript4.h` it compiles against are vendored from R82 in `Modules/VapourSynth/Sources/CVapourSynth/include/`, LGPL-2.1-or-later and unmodified, with the LGPL-2.1 text (`COPYING.LESSER`) next to them. Flow uses only their data structure layouts and small macros, which LGPL-2.1 §5 leaves unrestricted, so the LGPL Compliance terms below do not apply.
- User-imported shaders and scripts: licensing is the user's responsibility.
- The Rust SDK's crate `flow-module-sdk` (`SDK/rust`) depends on objc2 (MIT), objc2-foundation (MIT), objc2-metal (Zlib OR Apache-2.0 OR MIT), and serde_json (MIT OR Apache-2.0), with their dependencies (MIT, MIT OR Apache-2.0, Unlicense OR MIT); Cargo builds them into the modules authors make, never into the app. `SDK/rust/Cargo.lock` pins their versions for the SDK's own builds.

## Development Only

Used by `Benchmarks/` only; never linked into or distributed with the app. Versions are pinned by `Benchmarks/Package.resolved`.

| Component             | Module       | License                                   | Use                           | Upstream                                           |
| --------------------- | ------------ | ----------------------------------------- | ----------------------------- | -------------------------------------------------- |
| benchmark             | `Benchmarks` | Apache-2.0                                | Benchmark runner              | https://github.com/ordo-one/benchmark              |
| malloc-interposer     | `Benchmarks` | Apache-2.0 (includes SwiftNIO code)       | Malloc counting               | https://github.com/ordo-one/malloc-interposer      |
| hdrhistogram-swift    | `Benchmarks` | Apache-2.0                                | Percentiles                   | https://github.com/HdrHistogram/hdrhistogram-swift |
| TextTable             | `Benchmarks` | MIT                                       | Text output                   | https://github.com/ordo-one/TextTable              |
| swift-argument-parser | `Benchmarks` | Apache-2.0 with Runtime Library Exception | Benchmark tool CLI            | https://github.com/apple/swift-argument-parser     |
| swift-system          | `Benchmarks` | Apache-2.0 with Runtime Library Exception | File I/O                      | https://github.com/apple/swift-system              |
| swift-atomics         | `Benchmarks` | Apache-2.0 with Runtime Library Exception | Atomics                       | https://github.com/apple/swift-atomics             |
| swift-numerics        | `Benchmarks` | Apache-2.0 with Runtime Library Exception | Math (via hdrhistogram-swift) | https://github.com/apple/swift-numerics            |

jemalloc (BSD-2-Clause) is not required: package-benchmark on Swift 6.3+ counts allocations with malloc-interposer.

The Rust SDK's tests (`SDK/rust`, dev-dependencies only, never in the published crates' builds or the app) also use the following; versions are pinned by `SDK/rust/Cargo.lock`.

| Component  | Module                | License                                                                 | Use                                      | Upstream                                   |
| ---------- | --------------------- | ----------------------------------------------------------------------- | ---------------------------------------- | ------------------------------------------ |
| bindgen    | `flow-module-sdk-sys` | BSD-3-Clause (dependencies: MIT, Apache-2.0, ISC, Unlicense OR MIT, Unicode-3.0) | Regenerating the bindings to compare     | https://github.com/rust-lang/rust-bindgen  |
| serde_json | `flow-module-sdk-sys` | MIT OR Apache-2.0                                                       | Reading the layout snapshot              | https://github.com/serde-rs/json           |

## Website

Used by `website/` only, deployed to https://flow.lanstar.dev; never linked into or distributed with the app. Versions are pinned by `website/bun.lock`. Code served to browsers is MIT, ISC, Apache-2.0, BSD, or OFL-1.1 only.

| Component | License | Use | Upstream |
| --- | --- | --- | --- |
| TanStack Start, Router, Query, Redact, Charts | MIT | Framework, React runtime, data fetching, charts | https://github.com/TanStack |
| Lingui (core, react) | MIT | Translations | https://github.com/lingui/js-lingui |
| Fumadocs (fumadocs-core, fumadocs-mdx) | MIT | Docs loading, search, TOC | https://github.com/fuma-nama/fumadocs |
| coss ui (copied into `website/src/components/ui/`) | MIT | UI components | https://github.com/cosscom/ui |
| Base UI | MIT | Component primitives | https://github.com/mui/base-ui |
| Tailwind CSS | MIT | Styling | https://github.com/tailwindlabs/tailwindcss |
| Shiki | MIT | Code highlighting | https://github.com/shikijs/shiki |
| Mermaid | MIT | Diagrams | https://github.com/mermaid-js/mermaid |
| Lucide | ISC | Icons | https://github.com/lucide-icons/lucide |
| Valibot | MIT | Schemas | https://github.com/open-circle/valibot |
| class-variance-authority | Apache-2.0 | Component variants | https://github.com/joe-bell/cva |
| cn | MIT | Class name merging | https://github.com/shadcn-ui/cn |
| Inter, Geist Mono (Fontsource) | OFL-1.1 | Self-hosted fonts | https://fontsource.org |

Build and test tools only, not served: Lingui's CLI, Vite plugin and native tools, Vite, oxlint, oxfmt (MIT); Wrangler (MIT OR Apache-2.0); Playwright (Apache-2.0); Lightning CSS, used by Tailwind (MPL-2.0); sharp's libvips, used by Wrangler's local server (LGPL-3.0-or-later).

## LGPL Compliance

Applies to FFmpeg, FriBidi, and libsmb2, the bundled LGPL components:

- Shipped as dynamic frameworks in `Contents/Frameworks/`; users may replace them (see below).
- FFmpeg must not be built with `--enable-gpl`, `--enable-nonfree`, or `--enable-version3`.
- Each GitHub Release attaches the DMG, and for FFmpeg, FriBidi, and libsmb2 the source tarball and its `BUILD_CONFIG.txt`; the build scripts `scripts/build-ffmpeg.sh`, `scripts/build-libass.sh`, and `scripts/build-libsmb2.sh` and FFmpeg's patch `scripts/ffmpeg-hls.patch` are in the source at that release's tag.

To replace a library:

1. Build it with `scripts/build-ffmpeg.sh`, `scripts/build-libass.sh`, or `scripts/build-libsmb2.sh` (or the configuration in `BUILD_CONFIG.txt`) and overwrite the framework in `Contents/Frameworks/`.
2. Re-sign the app ad hoc: `codesign --force --deep --sign - Flow.app`.

The re-signed app is no longer notarized; Gatekeeper may require approval in System Settings › Privacy & Security.

## FreeType Notice

Required by the FTL:

> Portions of this software are copyright © 2026 The FreeType Project (https://freetype.org). All rights reserved.

The year is that of the pinned FreeType version; update it with `FREETYPE_VERSION` in `scripts/build-libass.sh`.

## Adding Dependencies

- Verify license compatibility first, then update this file.
- Prohibited: GPL, AGPL, and non-commercial licenses (including Core ML model weights and built-in shaders). Exception: GPL code under an exception that permits distribution under other terms (glslang's parser, Bison-exception-2.2).
- LGPL components must be linked dynamically.
- Built-in shaders and code ported into Flow: permissive licenses only (MIT, BSD, ISC, Apache-2.0, etc.).
- Do not port code from LGPL projects (libplacebo, mpv, etc.); use them only as behavior references and reimplement from papers or specifications.
