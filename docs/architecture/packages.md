# Packages

> How the Swift packages are laid out, named, and layered, what may depend on what, and how C libraries are bridged. For the overview, see [`architecture.md`](../architecture.md).

## Directories

```
Flow/
├── Apps/FlowMac/                # App target
├── Benchmarks/                  # package-benchmark (docs/benchmark.md)
├── Packages/
│   ├── Core/                    # Player core, no implementations. Targets in Sources/<layer>/<target>/, tests in Tests/<layer>/
│   │   ├── Contract/            # See "Contract targets"
│   │   │   ├── FlowMedia/
│   │   │   ├── FlowDiagnostics/
│   │   │   ├── FlowPlayerAPI/
│   │   │   ├── FlowSettingsAPI/
│   │   │   └── FlowModuleAPI/
│   │   ├── Kernel/
│   │   │   ├── FlowComponents/  # Registered components by owner: ordering and revocation
│   │   │   ├── FlowGraph/       # Display Graph compilation, pass splitting, cost estimates; Frame Graph segments and time checks
│   │   │   ├── FlowController/  # PlayerController (implements PlayerAPI), built-in Properties, key bindings
│   │   │   ├── FlowSettings/    # Reads, writes, and watches settings.json and input.conf
│   │   │   ├── FlowEngine/      # Threads, queues, clock and A/V sync, seeking, component selection and fallback
│   │   │   └── FlowModuleHost/  # Activates and deactivates modules
│   │   └── Development/         # In Core because Core's own tests use them
│   │       ├── FlowSampling/    # Process, thread, and memory samplers
│   │       └── FlowTestSupport/ # Mock modules, RecordingComponentRegistrar, fixtures
│   ├── CLI/                     # Command line tool flow (FlowCLITool), and FlowCLI, which it shares with the app: flow://open links, Command socket
│   ├── Composition/             # FlowComposition: the only place that assembles Modules/*; used by the app and Benchmarks
│   ├── IntegrationTests/        # End-to-end playback: real modules with a mock or offscreen output
│   ├── Library/                 # FlowLibrary: playback history and per-file overrides (SwiftData)
│   ├── MCP/                     # FlowMCP: MCP server (Streamable HTTP, loopback only)
│   ├── ModuleSDK/               # For module authors, synced to flow-module-sdk: C ABI, Swift SDK, fake host, shader plugin
│   ├── ModuleTools/             # FlowModuleFormat (reads and validates manifests and .flowmodule), flow-module, EmbedSDKFiles plugin
│   ├── ModuleUI/                # FlowModuleUI: contract for module views (SwiftUI)
│   └── UI/                      # FlowUI: SwiftUI interface
├── Modules/                     # Implementations, linked statically except the LGPL libraries
│   ├── File/                    # File MediaSource
│   ├── Network/                 # HTTP(S), WebDAV, and SMB MediaSources
│   ├── FFmpeg/                  # Demuxer; software video, audio, and subtitle decoders
│   ├── VideoToolbox/            # Hardware video decoder
│   ├── Dav1d/                   # AV1 software decoder
│   ├── AVAudio/                 # AVAudioEngine AudioOutput
│   ├── CoreAudio/               # Passthrough AudioOutput with exclusive device access (Core Audio HAL)
│   ├── Libass/                  # ASS subtitle renderer
│   ├── Effects/                 # Display Graph nodes: scalers and sharpen
│   ├── GLSL/                    # Compiles GLSL to MSL with binding information (glslang, SPIRV-Cross)
│   ├── UserShaders/             # Nodes for user shaders (.glsl, .metal)
│   ├── VapourSynth/             # VSRuntime, script nodes, and their settings; loads the user's VapourSynth with dlopen
│   ├── SVP/                     # mpv IPC socket for SVP Manager and the vapoursynth.svp node type
│   ├── External/                # Installs, lists, and loads .flowmodule; crash recovery; conformance runner flow-module-conformance
│   │   └── TestModules/         # C and SDK modules for the tests
│   └── Metal/                   # Display, Frame Graph, and image runtime; layer and offscreen presenters
│       ├── Plugins/             # Compiles a target's Shaders/*.metal into <target>.metallib at build time (also for Effects)
│       └── Shaders/             # Include/Flow/ is the Shader ABI (modules.md#metal)
├── SDK/                         # Sources of the module SDKs (modules.md#sdk)
│   ├── abi/                     # flow_module.h (the C ABI), layout snapshot, layout dump tool
│   ├── conformance/             # SPEC.md of the standard sample module, and scenarios/
│   ├── rust/                    # Rust SDK, sample module, and template
│   ├── c/, cpp/, swift-template/  # Templates for flow-module init
│   └── copies.txt               # Which files are copies of which source
├── Vendor/                      # XCFrameworks and Licenses/ made by scripts/build-*.sh, not committed; Package.swift declares FFmpeg's
├── community/                   # modules.json: the Community Modules list (modules.md#community-modules)
└── docs/
```

## Naming

Directories and packages are named by role (`Core`, `UI`, `FFmpeg`). Products and modules add the prefix `Flow` (`FlowUI`, `FlowFFmpeg`), so they never clash with Apple frameworks. A package has one library product, `Flow<Directory>`, except:

- `Core`, `Vendor`, `ModuleSDK`, and `ModuleTools` have several products, named by role. `IntegrationTests` has none.
- `Metal` also has the plugin `MetalLibraryPlugin`, and `External` the executable `flow-module-conformance`.
- `ModuleSDK` has `FlowModuleABI`, `FlowModuleSDK`, `FlowModuleSDKTesting`, and the plugin `FlowMetalLibrary`. `ModuleTools` has `FlowModuleFormat`, the executable `flow-module`, and the plugin `EmbedSDKFiles`.

## Layers

Core's layers are the directories under `Sources/`; `check-deps.sh` reads a target's layer from its path.

| Layer | Location | May depend on |
| --- | --- | --- |
| Contract | `FlowMedia`, `FlowDiagnostics`, `FlowPlayerAPI`, `FlowSettingsAPI`, `FlowModuleAPI` | Contract |
| Kernel | `FlowComponents`, `FlowGraph`, `FlowController`, `FlowSettings`, `FlowEngine`, `FlowModuleHost` | Contract, kernel |
| Module UI contract | `ModuleUI` | `FlowModuleAPI`, `FlowPlayerAPI` |
| Modules | `Modules/*` | Contract except `FlowSettingsAPI`, `FlowModuleUI`, runtime modules, language frontends. `External` also `FlowModuleABI` and `FlowModuleFormat`. Tests and executables also development targets |
| Composition | `Composition` | Contract, kernel, modules, `FlowModuleUI`. Tests also development targets |
| Frontends | `UI`, `MCP`, `Library` | `FlowMedia`, `FlowDiagnostics`, `FlowPlayerAPI`, `FlowSettingsAPI`. `UI` also `FlowModuleUI` |
| Module SDK and tools | `ModuleSDK`, `ModuleTools` | No other package. `ModuleTools` uses only system frameworks |
| Command line | `CLI` | No other package. `FlowCLI` uses only Foundation, and `flow` adds AppKit, so the tool links no player code |
| App | `Apps/FlowMac` | Frontends, `FlowCLI`, `FlowComposition`, `FlowMedia`, `FlowDiagnostics`, `FlowPlayerAPI`, `FlowSettingsAPI` |
| Development | `FlowSampling`, `FlowTestSupport` | Contract except `FlowSettingsAPI`. Not linked into the app |
| Tools | `IntegrationTests`, `Benchmarks` | Anything. Not linked into the app |

A *runtime module* implements a runtime (`FlowMetal`, `FlowVapourSynth`). A *language frontend* depends on no Flow target (`FlowGLSL`).

## Contract targets

| Target | Contents |
| --- | --- |
| `FlowMedia` | Media and time: tracks, codec and chroma formats, color and HDR metadata, standard color formulas, output color, frame geometry, media and host time, frame rate, seek mode |
| `FlowDiagnostics` | Logs, signposts, and counters, including those display runtimes report (`DisplayCounters`) |
| `FlowPlayerAPI` | What frontends use to control and read the player: Commands, Properties, Events, statistics, thumbnails, key bindings, built-in names, and the registry for them (`VocabularyRegistry`). Also `CatalogModule` and `ModuleUpdate`, which `FlowExternal` needs and could not see in `FlowSettingsAPI` |
| `FlowSettingsAPI` | For frontends only: reading and writing the user's settings files (`UserSettings`), installing modules (`ModuleInstaller`), crash notices (`CrashNotice`). Modules cannot see it |
| `FlowModuleAPI` | What implementations exchange: `FlowModule`, extension point protocols, `ComponentRegistry`, packets, frames, stream and PCM formats, `DisplayPlan`, and shared building blocks |

- Only `FlowModuleAPI` uses CoreVideo and IOSurface, as opaque carriers of `CVPixelBuffer` (and in `PixelBufferPool`, which makes them). The other contract targets do not import CoreVideo, CoreMedia, or IOSurface.
- When both layers describe a concept, `FlowMedia` has the source's description and `FlowModuleAPI` the data plane layout: `ChromaFormat` and `ChromaSubsampling`, `AudioFormat` and `PCMFormat`.
- `FlowPlayerAPI` cannot see `FlowModuleAPI`, so statistics report data plane formats by name, as in `PlayerStatistics.Video.pixelFormat`.
- `FlowModuleAPI` is the only dependency the kernel and all modules share, and modules may not depend on each other. Code that both sides or several modules need to meet the contract therefore lives there: `SPSCRing`, `LatestMailbox`, `OutputTimeline`, `PacketTimeline`, `PixelBufferPool`.
- An official feature that `FlowModuleAPI` cannot express is an interface defect.

## Dependency direction

Dependencies only point down. `check-deps.sh` reads this block to check Core's targets:

```
Apps → {FlowUI, FlowMCP, FlowLibrary, FlowCLI, FlowComposition}
FlowComposition → {FlowModuleHost, FlowEngine, FlowSettings, FlowController, FlowComponents, FlowModuleUI, Modules/*}
FlowUI → FlowModuleUI → FlowModuleAPI
{FlowUI, FlowMCP, FlowLibrary} → FlowPlayerAPI
{FlowUI, FlowLibrary} → FlowSettingsAPI → FlowPlayerAPI
FlowModuleHost → FlowComponents
FlowEngine → {FlowGraph, FlowComponents, FlowController}
FlowSettings → {FlowController, FlowSettingsAPI}
{FlowGraph, FlowComponents} → FlowModuleAPI → FlowPlayerAPI → {FlowMedia, FlowDiagnostics}
{FlowController, FlowSettings, FlowEngine, FlowModuleHost} → FlowDiagnostics
FlowController → FlowPlayerAPI
{FlowSampling, FlowTestSupport} → FlowModuleAPI
Modules/* → {FlowModuleAPI, FlowDiagnostics, FlowModuleUI}
FlowExternal → {FlowModuleABI, FlowModuleFormat, FlowMetal}
FlowModuleConformance → {AllocationCounter, FlowExternal, FlowMetal, FlowModuleABI, FlowModuleFormat, FlowTestSupport}
```

- `FlowModuleAPI` depends on `FlowPlayerAPI` only for `ModuleContext.player` and `ModuleContext.vocabulary`, through which modules use and register Commands and Properties.
- `FlowEngine` and `FlowSettings` use `FlowController` only through protocols, never `PlayerController`: the engine through `PlayerBackend`, the settings files through `SettingsSink`, which can only apply settings.
- Modules may also use vendored libraries. They never depend on the kernel; tests record registrations with `RecordingComponentRegistrar`.
- `ModuleSDK` and `ModuleTools` depend on no other package, so module authors do not need Flow's source. Of Flow's targets, only `FlowExternal` and its conformance runner use them, and only `FlowModuleABI` and `FlowModuleFormat`; the runner also embeds the scenarios with the `EmbedSDKFiles` plugin. `ModuleSDK` uses no `unsafeFlags`, which SwiftPM rejects in a dependency referenced by version.
- Frontends and the app control the player and read statistics only through `PlayerAPI`; the app gets it from `FlowPlayer`. Frontends do not depend on each other. Their tests may use `FlowController`, for a real `PlayerController` with stub handlers, and `FlowUI`'s also `FlowSettings`, for a real `SettingsFile` in a temporary directory.

## Boundary rules

### Imports

- `Core` must not import or link SwiftUI, AppKit, Network, Metal, VideoToolbox, AVFoundation, AVFAudio, AudioToolbox, MediaPlayer, SwiftData, Core ML, or vendored C libraries (SwiftLint `core_banned_import`, `core_banned_link`). The module UI contract needs SwiftUI, so it is a package of its own, `FlowModuleUI` (see [Module UI](modules.md#module-ui)).
- `FlowMedia`, `FlowDiagnostics`, and `FlowPlayerAPI` must not import CoreVideo, CoreMedia, or IOSurface (SwiftLint `frontend_contract_banned_import`).
- The app and frontends must not import with `@_spi` or `@testable`.

### Visibility

- A module's public API is its `FlowModule` type. Its tests reach the rest with `@testable import`, and tools in the same package with `package`. Exceptions:
    - Runtime modules publish their node protocols and runtime id, for modules that implement nodes.
    - Language frontends register nothing and publish their compile API.
    - `FlowEffects` publishes its nodes, and `FlowUserShaders` its parsed shader types.
- Types only Benchmarks need, such as `FrameQueue` and `PlaybackClock`, are opened with `@_spi(Benchmark)`, with only contract types in their signatures.
- A module's hot path types, such as `SurfaceTextureCache` and `FrameReorder`, stay internal, so their frameworks need no `public import`. Micro benchmarks measure them through probes such as `TextureCacheProbe`, compiled only with the `Metrics` trait and so not in the app.
- `FlowPlayer` opens, also as `@_spi(Benchmark)`, an init that picks modules and required components, plus extra presenters, nodes, and surfaces. It never exposes `ComponentStore`, the display runtime, or `PlayerSession`.

### Checks

`Package.swift` declares dependencies, and explicit module builds limit imports to the dependency closure. The closure includes indirect dependencies (`FlowUI` can see `FlowModuleAPI` through `FlowModuleUI`), so scripts check the rest. Both run in `prek`:

- `scripts/check-deps.sh` first tests its own rules with violations, then checks that:
    - each package depends only on what [Layers](#layers) allows (`IntegrationTests` and `Benchmarks` are free)
    - each Core target lives in `Sources/{Contract,Kernel,Development}/<target>`, appears in the block under [Dependency direction](#dependency-direction), and depends only on targets below it there
    - `ModuleSDK` and `ModuleTools` depend on no package, and `ModuleSDK` uses no `unsafeFlags`
    - packages and library products follow [Naming](#naming)
    - `project.yml` links only products the app may use, names each product, and uses no `include` or templates
    - the app, frontends, and `CLI` import only the Flow modules they may, without `@_spi` or `@testable`
- `scripts/check-settings.sh` checks that:
    - every `Package.swift` has the same shared settings block, and `project.yml` matches it: `MemberImportVisibility`, `ExistentialAny`, `InternalImportsByDefault`, and warnings as errors. Only types in public API are `public import`ed, so vendored C types cannot leave a module through its API
    - the `FlowMac` scheme lists every package test target, which gives sourcekit-lsp their compile flags

  The module templates in `SDK/` are exempt.

## Optimization levels

Release builds use `-O`, with these exceptions. Never build a data plane target with `-Osize`.

- **`-Osize`** (`unsafeFlags`, release only) for targets off the data plane (see [Thread classes](engine.md#thread-classes)): `FlowUI`, `FlowMCP`, `FlowLibrary`, `FlowCLI`, `FlowController`, `FlowSettings`, `FlowSettingsAPI`, `FlowModuleHost`. This makes the main executable about 0.1 MB smaller; their most frequent work is updating `playback.position` every 0.25 seconds. `FlowComposition`, `FlowModuleUI`, `FlowModuleFormat`, and the app target do not shrink with it and stay at `-O`.
- **`KEEP_PRIVATE_EXTERNS=YES`** in `scripts/build.sh` and `scripts/bench.sh size`. Xcode prelinks each package target into one `.o` and by default makes hidden weak symbols local, so each target keeps its own copy of the same generic specialization. With the setting they merge, for another 0.1 MB.
- **Link order**: the linker keeps the first copy of a merged symbol, so `-O` objects must come before `-Osize` ones, or the data plane would call code built for size. `FlowComposition` therefore lists its `-O` dependencies first, and last among them those that bring in an `-Osize` target, such as `FlowEngine`. This is also why `FlowModuleFormat`, linked with `FlowExternal` before `FlowEngine`, cannot use `-Osize`. `bench.sh size` checks the link map with `scripts/check-link-order.sh`.
- **`-disable-reflection-metadata`** (release only) for `FlowFFmpeg`, `FlowVideoToolbox`, `FlowDav1d`, `FlowLibass`, `FlowExternal`, `FlowCoreAudio`. A field that points to a C struct pulls the reflection data and metadata of the whole chain of C types into the executable; dropping them saves about 92 KB and leaves the machine code unchanged. In these modules, `String(describing:)`, `Mirror`, and the release debugger show only type names, so error types must implement `CustomStringConvertible`. `FlowVapourSynth` keeps its metadata (about 16 KB): it has a settings page, and SwiftUI finds `@State` and `@Environment` through reflection.

Two coding rules also keep the binary small:

- Contract and value types are only `Equatable`. Add `Hashable` when a type is a `Set` or `Dictionary` key or a SwiftUI identity; each conformance costs about 0.5-1.6 KB.
- Log and send control plane signposts through the non-inlined functions in `FlowDiagnostics` (`Logger.publish`, `Logger.failure`, `FlowSignpost.beginControl`, `FlowSignpost.endControl`). Interpolating into `Logger` or `OSSignposter` expands to about 0.5-1.5 KB per call site. Mark error handling that calls them on the data plane `@inline(never)`, or it becomes small enough to be inlined into the per-packet loop.

## C libraries

- C types and pointers stay inside the module that uses them; only `FlowModuleAPI` types cross its boundary.
- `Vendor/Package.swift` declares FFmpeg's XCFrameworks, because `FlowFFmpeg` and `FlowVideoToolbox` (for the H.264 and HEVC parsers) share them and SwiftPM does not let two packages declare one binary target. Every other XCFramework is declared by the one module that uses it.
- SwiftPM copies the headers of all static XCFrameworks into one `include/`, so dav1d's module map lives in a `dav1d/` subdirectory to avoid clashing with libass's.
- Components of one module may recognize their own `Packet.owner` and share C objects, as the audio decoder does by borrowing the demuxer's `AVBufferRef`. Do this only to save an allocation or a copy; the output must depend only on contract fields.
- Allocate `AVPacket` and `AVFrame` once, when the component is made, reuse them with `av_packet_unref` and `av_frame_unref`, and free them in `deinit`. FFmpeg still allocates data buffers on each call, so use it only on throughput threads (see [Thread classes](engine.md#thread-classes)).
- A pointer from `withUnsafe*` must not escape its closure. For longer use, `allocate` the memory and give it an owner.
- C callbacks are `@convention(c)` and get their context from `Unmanaged.passUnretained(self).toOpaque()`. If the owner can die before the C side, use `passRetained` and `release()` it on teardown.
- C callbacks run on the library's own threads: follow the rules of that thread's class, never block, and never touch actor state.
- The only patch to third-party source is `scripts/ffmpeg-hls.patch`. libavformat's HLS demuxer opens only URLs of built-in protocols, and Flow builds none, since modules do all I/O. The patch makes it accept `http`, `https`, and `file` URLs when the caller does the I/O (`AVFMT_FLAG_CUSTOM_IO`). `scripts/build-ffmpeg.sh` applies it and stops if it does not fit a new FFmpeg version. The patched file carries a notice (see [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)).
