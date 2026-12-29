# Flow

A native macOS video player for Apple Silicon: a playback engine, a GPU image processing pipeline, and AI enhancement, built from modules behind stable interfaces.

## Commands

- `prek`: SwiftFormat, SwiftLint, the `scripts/check-*.sh` checks listed in `prek.toml`, and `website/prek.toml` (oxfmt, oxlint, typecheck, bun test). Pre-push also runs `scripts/test.sh`
- `scripts/test.sh [<dir>...]`: tests the given packages (default: all) with the `Metrics` trait and Metal API and shader validation. All packages share two builds in `.build/tests/`; given ones use their own `.build`. A test target that runs longer than `FLOW_TEST_TIMEOUT` seconds (default 600) is sampled to `tmp/test-timeout/`, killed, and fails. Use `swift test --package-path <dir>` only when you need `--filter`. See `docs/architecture.md#testing`
- `scripts/generate-project.sh [--lsp]`: generates Flow.xcodeproj. Run it after changing `project.yml` or adding or removing files in `Apps/FlowMac`; `--lsp` also writes `buildServer.json` for sourcekit-lsp. After changing FlowMac, verify with `xcodebuild -scheme FlowMac -skipPackagePluginValidation build`
- `scripts/generate-brand.py [--png DIR]`: regenerates `brand/`, `Apps/FlowMac/AppIcon.icon`, and the website's icons. Change brand assets only in the script; see `docs/brand.md`
- `swift run -c release --package-path Benchmarks FormatMatrix [--filter REGEX] [--frame N]`: draws the same frame in every codec, pixel format, and color space through the player and compares it with a reference, into `tmp/format-matrix/sheet.png`. Needs Homebrew ffmpeg
- `swift run -c release --package-path Benchmarks ShaderBench [--filter REGEX] [--out DIR] [--reference DIR]`: GPU time and output drift of the display pass and the `FlowEffects` nodes. `Benchmarks/ShaderBench/ab.py BASE NEW` compares two builds in turns; see `docs/benchmark.md#shader`
- `scripts/build.sh`: builds Flow.xcarchive, Flow.app, and flow-module (ad hoc signed)
- `scripts/install.sh`: builds and installs with the release's Cask from the local tap `local/flow`
- `scripts/sign.sh [--no-notarize]`: signs and packages the DMG and the flow-module zip
- `scripts/release.sh <major|minor|patch>`: bumps the version and `CHANGELOG.md`, and tags. CI builds and publishes the pushed tag. Branch rules are in `.agents/skills/release/`
- `bun --cwd website run dev|build|preview|test|extract|e2e`: the website. `build` checks the links in `docs/`, the sidebar, and `Benchmarks/History/`; `test` also checks the links in `roadmap/` and the `docs/` anchors in code comments; `extract` updates the message catalogs after a text of the site changes; `e2e` runs Playwright on the build. After changing `docs/` run `build` and `test`; after changing `roadmap/` run `test`

### Benchmark

`docs/benchmark.md` explains the design and gates; `scripts/bench.sh --help` the requirements, exit statuses, and environment variables. Run from the repo root. A filter is a regex that must match a whole benchmark name; `list` prints the names.

```sh
scripts/bench.sh                   # size + micro; required after changing hot paths, FlowGraph, Core, or dependencies
scripts/bench.sh size              # binary size; gated on the baseline only
scripts/bench.sh micro [filter]    # micro benchmarks, against Thresholds/ and the baseline
scripts/bench.sh playback [filter] # playback scenarios, against Thresholds/ and the baseline
scripts/bench.sh launch [filter]   # Flow.app on screen to its first frame (cold needs sudo, warm); Thresholds/ only
scripts/bench.sh compete [filter]  # Flow.app against IINA, mpv, VLC, and QuickTime Player; report only
scripts/bench.sh compare [target]  # Markdown diff of the last size, micro, or playback run against History/; for PRs
scripts/bench.sh list [target]     # benchmark names
scripts/bench.sh baseline          # on the gate machine: record its baseline and append to History/, committed on its own
```

## Principles

- **Interfaces apart from implementations**: the core defines interfaces and owns logic, lifecycle, and the control plane. Decoding, rendering, and output are replaceable modules.
- **Zero-copy first**: from decoder output to display, frames stay in IOSurface, `CVPixelBuffer`, or `MTLTexture`; the CPU doesn't move pixels.
- **Everything is a node**: image processing is a Frame Graph and a Display Graph. The core defines the node and runtime interfaces; modules implement runtimes such as Metal and VapourSynth.
- **Everything is a Command or Property**: the UI, shortcuts, and modules all operate the player through one Command and Property system, as in mpv.
- **Measurable**: every stage has signposts and live statistics. Performance decisions need data.

## Architecture

- `Packages/Core/Sources/Contract`: the contract (`FlowMedia`, `FlowDiagnostics`, `FlowPlayerAPI`, `FlowSettingsAPI`, `FlowModuleAPI`)
- `Packages/Core/Sources/Kernel`: the kernel (`FlowEngine`, `FlowGraph`, `FlowController`, `FlowSettings`, `FlowComponents`, `FlowModuleHost`)
- `Packages/Core/Sources/Development`: for development (`FlowSampling`, `FlowTestSupport`); the app doesn't link them
- `Modules/*`: implementations of the extension points
- `Packages/Composition`: the only place that assembles modules
- `Packages/UI`, `Packages/MCP`, `Apps/FlowMac`: frontends and the app; they operate the player only through `PlayerAPI`
- `Packages/CLI`: the command line tool `flow`; links no player code and hands over to the app through `flow://open` and a Unix socket
- `Packages/ModuleSDK`, `Packages/ModuleTools`, `SDK/`: what third-party module authors use: the Swift SDK, `flow-module`, the C ABI, and the Rust SDK

## Conventions

- When a task matches a Skill's description, read its whole `SKILL.md` before changing anything; `docs/` is no substitute. A Skill wins over this file
- Before changing a hot path (Demuxer, VideoDecoder, AudioOutput, Presenter, the SPSC ring, the FFmpeg, dav1d, or libass bridges), read `docs/architecture/engine.md#thread-classes`, `docs/architecture/engine.md#spsc-ring-buffer`, `docs/architecture/engine.md#zero-copy`, and `docs/architecture/packages.md#c-libraries`
- Before changing several packages, read `docs/architecture/packages.md#boundary-rules`. `docs/architecture/packages.md` covers directories, layers, and dependencies; `docs/architecture.md#system-overview` the data flow
- Use one term per concept; don't mix synonyms
- What users change in the settings window or `settings.json` is always a "setting". "Configuration" is only for construction parameters in code (such as `EngineConfiguration`). Don't name a type plain `Settings`: it collides with SwiftUI's `Settings` scene
- Implementation comments say only why; public API gets a short `///` on how to use it
- Releases go only to GitHub Releases and the Homebrew Cask, never the Mac App Store; don't design for the App Sandbox or App Store review
- Before adding a third-party dependency, check its license, and update `THIRD_PARTY_NOTICES.md`
- Suppress SwiftLint and SwiftFormat only with `disable:next` or `disable:this` naming the rule, with the reason after `-`. Add opt-in rules one at a time

### Documentation

- Write docs, comments, and the changelog in English, and keep them short. Texts of the website are in English in the source and translated in `website/src/locales/` (`website/DESIGN.md` §11)
- Record user-visible changes under `[Unreleased]` in `CHANGELOG.md`, in the same commit. The only sections are `Added`, `Improvement`, and `Fixed`
- `docs/` holds usage, guides, and design of what is implemented, without status words such as "currently" or "to do". What isn't implemented goes in `roadmap/`, under the headings of the matching `docs/` file (an H2 of `roadmap/architecture.md` matches a section of `docs/architecture.md` or a file in `docs/architecture/`). `roadmap/` may link to `docs/`, never the reverse
- When a feature is done, move its section from `roadmap/` to `docs/` in the same commit, rewritten as it works
- In `docs/requirements.md`, end a requirement that `roadmap/` doesn't plan or design yet with `— unplanned`, the one status marker allowed in `docs/`. Remove it in the commit that adds the design
- List supported formats only in `docs/codecs.md` and link to it elsewhere. Update it in the same commit as the components `scripts/build-ffmpeg.sh` enables, a decoder's `support`, or code that refers to it
- Refer to docs in code comments by path and anchor, such as `docs/architecture/engine.md#decoding`, without the anchor for a whole document; only to `docs/`. When you rename a heading, update every reference
- Name files in `docs/` in kebab-case, such as `getting-started.md`; the name is the website's slug

## Docs

- `docs/getting-started.md`: opening videos, playback controls, shortcuts
- `docs/installation.md`: installing, updating, building from source
- `docs/codecs.md`: supported containers and codecs
- `docs/settings.md`: settings, where they are stored, playback properties
- `docs/cli.md`: the command line tool `flow` and `flow://open` links
- `docs/properties.md`: Property design rules, list, and behavior
- `docs/mcp.md`: the MCP server
- `docs/module-sdk.md`: writing modules: `flow-module`, the SDKs, `.flowmodule`, versions
- `docs/requirements.md`: requirements
- `docs/architecture.md`: principles, technology, overview, testing, decisions, risks
- `docs/architecture/packages.md`: packages, layers, boundary rules, C libraries
- `docs/architecture/engine.md`: threads and hot paths, SPSC ring, core protocols, zero-copy, clock, seeking
- `docs/architecture/rendering.md`: Frame Graph, Display Graph, and rendering
- `docs/architecture/modules.md`: module model, Module API, each built-in module
- `docs/architecture/player-api.md`: Commands and Properties, platform integration
- `docs/architecture/audio.md`: audio output
- `docs/architecture/subtitles.md`: subtitles
- `docs/benchmark.md`: benchmark design and gates
- `docs/compete.md`: comparison with other players, generated by `compete --record`
- `docs/brand.md`: mark, colors, and app icon
- `website/DESIGN.md`: website design
- `SDK/conformance/SPEC.md`: what a module SDK must pass
- `roadmap/architecture.md`, `roadmap/benchmark.md`: designs that are not implemented
- `roadmap/implementation-plan.md`: plan, known issues, next steps
