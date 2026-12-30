# Architecture

> Flow is a native macOS video player for Apple Silicon: a playback engine, an image processing framework, and replaceable modules.

Details:

- [`architecture/packages.md`](architecture/packages.md): packages, layers, contract targets, dependency direction, boundary rules, C libraries
- [`architecture/engine.md`](architecture/engine.md): playback engine: threads and hot paths, core protocols, zero-copy, clock, seeking
- [`architecture/rendering.md`](architecture/rendering.md): Frame Graph, Display Graph, and rendering
- [`architecture/modules.md`](architecture/modules.md): module model and Module API
- [`architecture/player-api.md`](architecture/player-api.md): Commands, Properties, and platform integration
- [`architecture/audio.md`](architecture/audio.md): audio output
- [`architecture/subtitles.md`](architecture/subtitles.md): subtitles

---

## Goals and principles

- Goals: see [`requirements.md`](requirements.md).
- Principles: see [`AGENTS.md`](../AGENTS.md#principles).
- **Core/module boundary**: the core decides how frames flow: threads, queues, clock, generations, and when to process or drop a frame. Modules decide what frames look like: parsing, decoding, pixel transforms, GPU encoding, output. The core moves each frame as an opaque IOSurface-backed `CVPixelBuffer` and never reads or writes its contents.

---

## Technology

| Area | Choice | Modules | Why |
| --- | --- | --- | --- |
| Language | Swift, Metal Shading Language, a little C | - | C stays at the edge of vendored libraries |
| System | macOS 26 or later, built with Xcode 27 | - | Metal 4 and current SwiftUI without `#available` branches |
| Demuxing | FFmpeg `libavformat` (LGPL, dynamic) with only the needed components and no protocols; see [Containers](codecs.md#containers) | `FlowFFmpeg` | A new container is one more component; a small build reduces size and attack surface |
| Network sources | URLSession for HTTP(S) and WebDAV with range requests; libsmb2 (LGPL, dynamic) for SMB; see [Network](architecture/modules.md#network) | `FlowNetwork` | System TLS, proxy, and HTTP/2; SMB needs no mount; reads can time out and be interrupted |
| Video decoding | VideoToolbox hardware decoding (VP9 through the supplemental decoder, AV1 on chips that have it); `libavcodec` in software as the fallback, dav1d (BSD, static) for AV1; see [Video](codecs.md#video) | `FlowVideoToolbox`, `FlowFFmpeg`, `FlowDav1d` | Hardware saves power; software covers what it does not support |
| Audio decoding | `libavcodec` and `libswresample`; see [Audio](codecs.md#audio) | `FlowFFmpeg` | Covers common codecs and resamples to the output format |
| Subtitle decoding | `libavcodec`, with text subtitles converted to ASS events; see [Subtitles](codecs.md#subtitles) | `FlowFFmpeg` | The renderer handles one text format |
| Subtitle rendering | libass with FreeType and HarfBuzz (static) and FriBidi (dynamic); fonts through Core Text | `FlowLibass` | The de facto ASS renderer, with full effects and embedded fonts |
| Persistence | SwiftData with an explicit store location | `FlowLibrary` | Playback history in Flow's own folder, not the store unsandboxed apps share by default |
| Audio output | AVAudioEngine (`AVAudioSourceNode`), at most stereo; passthrough through Core Audio HAL in hog mode | `FlowAVAudio`, `FlowCoreAudio` | Device changes and pitch-preserving speed; passthrough bursts must not be mixed |
| GPU | Metal 4 (`MTL4CommandQueue`, argument tables) | `FlowMetal` | Low submission overhead |
| UI | SwiftUI; the app wraps the `CAMetalLayer` video view in `NSViewRepresentable` | `FlowUI`, `FlowMetal`, app | The video layer needs exact control |
| Shaders | Built-in MSL compiled to a metallib at build time | `FlowMetal`, `FlowEffects` | No shader source to compile at run time |
| User shaders | mpv-compatible GLSL (glslang to SPIR-V, SPIRV-Cross to MSL, both static) or MSL, compiled at run time with `MTL4Compiler` and cached | `FlowGLSL`, `FlowUserShaders` | GLSL reuses mpv's shaders; MSL reaches Metal-only features |
| Modules | Built-in modules are linked statically; external modules join as `ExternalModule`; all run in-process | `Modules/*` | Full SwiftUI and no overhead on hot paths |
| Build | Xcode project (XcodeGen) over local Swift packages; vendored libraries are XCFrameworks | - | Clear boundaries, each package tested alone |
| Distribution | GitHub Release and Homebrew (Flow as a Cask, `flow-module` as a formula); see `.agents/skills/release/` | - | No sandbox or review limits |

> **Licensing**: Flow is Apache-2.0. The LGPL components (FFmpeg, FriBidi, libsmb2) ship as dynamic frameworks; the rest is linked statically. [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) lists them and how Flow meets their terms. Open source licenses grant no codec patents, so patent-sensitive formats go to VideoToolbox first.

---

## System overview

### Structure

```mermaid
flowchart TB
    subgraph App["App and frontends"]
        UI[FlowUI<br/>playback controls]
        Platform[Platform integration<br/>Now Playing, MCP, shortcuts]
        Lib[FlowLibrary<br/>playback history]
    end

    subgraph Asm["Composition"]
        Root[FlowComposition<br/>composition root]
    end

    subgraph Core["Core: contract + kernel"]
        Cmd[FlowController<br/>implements PlayerAPI]
        Set[FlowSettings<br/>settings.json, input.conf]
        Engine[FlowEngine<br/>state machine, threads, clock, component selection]
        Graph[FlowGraph<br/>compiles Frame Graph and Display Graph]
        Host[FlowModuleHost<br/>activates and deactivates modules]
        Components[FlowComponents<br/>registered implementations]
        API[[FlowModuleAPI<br/>extension point protocols]]
        PAPI[[FlowPlayerAPI<br/>PlayerAPI, Command, Property, Event]]
        SAPI[[FlowSettingsAPI<br/>UserSettings]]
        Shared[[FlowMedia, FlowDiagnostics<br/>media values, logs, signposts, counters]]
    end

    subgraph Mods["Modules: implementations"]
        Media[MediaSource, Demuxer<br/>File, Network, FFmpeg]
        Dec[Decoder<br/>VideoToolbox, FFmpeg, Dav1d]
        RT[DisplayRuntime<br/>Metal4]
        Out[Presenter, AudioOutput<br/>Metal, AVAudio, CoreAudio]
        Sub[SubtitleRenderer<br/>Libass]
    end

    MUI[[FlowModuleUI<br/>module views]]

    UI --> PAPI
    UI --> MUI
    MUI --> API
    Mods -.->|register views| MUI
    Platform --> PAPI
    Lib --> PAPI
    UI --> SAPI
    SAPI --> PAPI
    Set -.->|implements| SAPI
    Cmd -.->|implements| PAPI
    API --> PAPI
    PAPI --> Shared
    App --> Root
    Root --> Host
    Root --> Engine
    Root --> Set
    Set -->|applies to| Cmd
    Engine -->|registers handlers| Cmd
    Engine --> Graph
    Engine -->|selects from| Components
    Engine -->|calls| API
    Graph -->|makes FramePlan and DisplayPlan| API
    Host -->|registers in| Components
    Components --> API
    Mods -.->|implement| API
```

### Data flow

```mermaid
flowchart LR
    Src[MediaSource] --> Dmx[Demuxer] --> PR((PacketQueue))
    PR --> VD[VideoDecoder] --> FS((FrameSink)) --> FQ((FrameQueue)) --> DP[DisplayPipeline] --> Pr[Presenter]
    FS -.->|with a Frame Graph| Root((RootFrameQueue)) --> Seg[Frame Graph segments<br/>FrameRuntime] --> FQ
    PR --> AD[AudioDecoder] --> AR((PCMBuffer)) --> RS((AudioRenderSource))
    PR --> SDec[SubtitleDecoder] --> SR[SubtitleRenderer] --> OQ((OverlayQueue)) --> DP
    AO[AudioOutput] -->|pulls samples, reports timestamps| RS --> Sync((SyncController)) --> Clk((Clock))
    Pr -->|vsync| DP
    Clk -->|media time that selects the frame| DP
```

Circles are owned by the core: queues, the clock, and the interfaces it implements. Boxes are interfaces that modules implement. When `render.frame-nodes` compiles to segments, the decoder writes to the root queue and the segments write to `FrameQueue`; see [Frame Graph](architecture/rendering.md#frame-graph).

---

## Observability and testing

### Observability

`FlowDiagnostics` defines the loggers, signposts, and counters. Modules and frontends use the same ones.

- **Logs**: `os.Logger` with subsystem `Flow`; the category is a stage (`engine`, `demux`, ...) or a module name (`FlowLog`). Send messages with `Logger.publish` or `Logger.failure`, which log public text and save binary size ([Optimization levels](architecture/packages.md#optimization-levels)). Interpolate into `Logger` directly only for `.debug` messages, which are not stored by default, and for private data such as file paths (`privacy: .private`).
- **Signposts** (`FlowSignpost`), visible in Instruments:

  | Plane | Intervals | Events | API |
  | --- | --- | --- | --- |
  | Data | demux, decode, audio decode, render | present | `begin`, `end`, `event`: `os_signpost`, which allocates nothing (`OSSignposter` allocates 3 times per interval) |
  | Control | load, seek, module activation, component creation, audio start, thumbnail, playback history lookup before a load | files handed to the app, video view entering a window | `beginControl`, `endControl`, `eventControl`: `OSSignposter` |

- **Statistics**: atomic counters in the engine and the display runtime, collected into `PlayerStatistics` with the chosen implementations and the negotiated formats. Frontends, modules, and Benchmarks all read `PlayerAPI.statistics` ([Statistics](architecture/player-api.md#statistics)). Statistics only observe; they never change behavior. For the zero-copy and pause counters, see [Zero-copy](benchmark.md#zero-copy) and [Pause, first frame, and pacing](benchmark.md#pause-first-frame-and-pacing).
- **Statistics OSD**: Property `window.statistics`, bound to `i` by default. It shows:
    - source and decoded formats, color and HDR metadata, output format, and tone mapping
    - passes, GPU time per frame, and decoded surfaces
    - dropped, late, and skipped frames, presentation latency, and the video sync mode (with `display-resample`, also vsyncs per frame and the speed corrections)
    - audio, subtitle, and input implementations, and audio underruns
    - one row per Frame Graph segment: nodes, time per frame, and the output rate if it retimes, or why it is bypassed; then skipped entries and the frames read ahead
    - one row per running Display Graph node: hook, pass, and its pass's GPU time per frame, marked if built-in steps share the pass

  Entries with no effect, such as a user shader whose hook never runs, and nodes bypassed for taking too long show the reason. Module nodes that are not selected, entries turned off, and steps an entry leaves out while its others run are not listed.

  The OSD reads once a second and redraws only when a value changed. While hidden or with no media open it has no view and reads nothing. Dropped, late, and skipped frames and underruns count from when the OSD appeared or the file opened. GPU time is the mean over the frames completed since the last read, or the latest frame if there were none.

### Testing

- **Unit tests** cover the clock, `display-resample`, resampler, volume, loudness meter (against BS.1770-4 and EBU Tech 3341), queues, state machine, registration, and Properties. Time-dependent code runs on a virtual clock. `display-resample` runs on a simulated display with a simulated 48 kHz device: 24p at 120 Hz shows each frame for exactly 5 vsyncs, 119.88 fps at 120 Hz for 1, 23.976p at 60 Hz for 3 and 2 in turn, and 25p at 60 Hz stays in `audio`.
- **Core integration tests** run `FlowEngine` and `FlowGraph` through whole playback lifecycles with mock modules, without a GPU or vendored libraries. Mocks live in `FlowTestSupport`; do not copy them into test targets. `FlowUI`, `FlowMCP`, and `FlowLibrary` cannot see `FlowModuleAPI`, so their tests register stub handlers (`StubEngine`, `StubPlayer`) on a real `PlayerController`.
- **Module tests** use the module, what it depends on, and `FlowTestSupport`, never the kernel; `RecordingComponentRegistrar` checks registration. Tests that need real packets read fixtures with a system framework, as `FlowVideoToolbox` does with AVFoundation. Paths across modules belong to `IntegrationTests`: real modules with a mock or offscreen output.
- **Boundary checks**: SwiftLint custom rules and `scripts/check-deps.sh`; see [Boundary rules](architecture/packages.md#boundary-rules).
- **Structure tests**: `Composition`'s tests run the shipped player with real decoding and an offscreen Metal 4 display. They check pass counts, zero-copy, and that nothing runs while paused or at the end; see [Structural metrics](benchmark.md#structural-metrics).
- **Skipping by capability**: a test that needs hardware or software the machine lacks is skipped by a condition trait with a reason, such as `.requiresMetal4`, `.requiresVideoToolboxDecoder(for:)`, `.requiresHardwareVP9`, or `.requiresCPUCounters`. Test the capability, never whether this is CI, and probe once per process. The traits live in each test target, because `FlowTestSupport` is in Core and may not import Metal or VideoToolbox. CI runs on a 3-core virtual machine without Metal 4, some VideoToolbox decoders, CPU counters, or VapourSynth, so GPU tests and `StructureTests` run only locally, on pre-push.
- **Builds**: `scripts/test.sh` builds all packages together, once without and once with the `Metrics` trait, so a target such as `FlowMedia` compiles twice rather than once per package. It uses SwiftPM's `--multiroot-data-file`, which is unsupported and may change with Xcode; `.xcode-version` pins the version. Given packages build into their own `.build`, as `swift test --package-path` does.
- **Concurrency**: `scripts/test.sh` runs each test target in its own process, the longest in the last run first. At most one process per three CPUs runs at once, each with at most one test per CPU, so timing tests get enough CPU. A test that follows every frame or measures the clock during playback runs on a virtual clock that advances only once the mock output and display keep up (`Harness.play(until:)`, `playAudio(until:)`). Tests share the main actor, so long computation runs off it.
- **Metal validation**: `scripts/test.sh` enables Metal API and shader validation (`man MetalValidation`) for Flow's shaders and module nodes. An error, such as an out-of-bounds access or a nil texture, is written to stderr and aborts the test process. Errors are reported after a command buffer completes, so work submitted last before the process exits can go unreported. The shipped app does not enable validation.
- **Golden files**: `DisplayPlan` and `DisplayCost` are compared with JSON snapshots; `FLOW_UPDATE_GOLDEN=1` rewrites them. The JSON encoding is in the tests, not in the contract. Color conversion compares GPU output with reference values.
- **Fixtures**: `scripts/make-fixtures.sh` makes the test clips.
- **User shaders**: frames the shipped player draws with test shaders are compared with mpv's screenshots, made by `scripts/make-shader-goldens.py`; see [UserShaders](architecture/modules.md#usershaders).
- **Format matrix**: `Benchmarks/FormatMatrix` encodes one test pattern with ffmpeg in each codec, pixel format, color space, range, chroma location, and container. The shipped player draws the same frame of each clip offscreen, and the result is compared with a reference computed from the source signal. Each cell of the contact sheet shows support (against [`codecs.md`](codecs.md)), whether the format and color were detected correctly, the color difference (CIEDE2000), and the frame number. Colors shown by the approximation table ([Output color](architecture/rendering.md#output-color)) are marked `approximated` and are not failures. The command exits with 1 if a case fails or regresses; it gates nothing. Options are at the top of its `main.swift`.
- **Pacing tests**: Playback scenarios check frame times on an offscreen virtual display link; see [Pause, first frame, and pacing](benchmark.md#pause-first-frame-and-pacing).
- **Performance tests**: see [`benchmark.md`](benchmark.md).

---

## Decisions

Numbers are permanent; never reuse or renumber them.

| # | Decision | Alternatives | Why |
| --- | --- | --- | --- |
| 1 | Own pipeline: FFmpeg demuxing, VideoToolbox decoding, Metal rendering | AVFoundation only | AVFoundation has no MKV, few subtitle formats, and no per-frame GPU pipeline |
| 2 | The graph converts YUV to RGB, not the decoder | BGRA from VideoToolbox | Controls color precision and chroma upsampling, and gives processing the native YUV |
| 3 | `display-resample` by default, falling back to the audio clock | Audio clock only; video clock only | When the refresh rate fits a whole or half multiple of the frame rate, a tiny audio resample removes judder, which matters most for frame interpolation. Otherwise audio continuity wins: gaps in sound are far more noticeable than dropped or repeated frames |
| 4 | Frame Graph (free order) plus Display Graph (fixed hooks) | One fixed hook graph; one free DAG | Work independent of the display can be ordered freely and mix runtimes; steps that depend on the display keep a fixed, predictable meaning |
| 6 | No actors on the data plane | Swift Concurrency everywhere | Hot paths need predictable latency, without executor scheduling and suspension jitter |
| 7 | LGPL components are linked dynamically | Static linking; a GPL build | Meets the LGPL's relinking terms and fits Flow's Apache-2.0 license |
| 8 | The core holds only interfaces and the control plane; every implementation is a module | Default implementations in the core | Implementations can be replaced, the core is testable with mocks, and official features use the same interfaces as extensions |
| 9 | User shaders use mpv's directives, with a GLSL or MSL body | Own format; GLSL only; MSL only | GLSL reuses mpv's shaders; MSL needs no translation and reaches Metal-only features; both share hook semantics and one parser |
| 10 | Nodes, runtimes, and language frontends are separate | Each language brings its own runtime | Nodes in different languages run in one segment and share its command buffer, aliasing, and timing; a new language needs only a frontend |
| 11 | The core owns queues, threads, and the clock | Each implementation manages its own | The core can guarantee lifecycle and real-time rules, and implementations need not rebuild them |
| 12 | The core does not abstract the GPU API | Cross-API textures and encoders in the core | Such an abstraction leaks and breaks zero-copy. The core passes only `VideoFrame` and `DisplayPlan`; runtimes use native types |
| 13 | Flow is Apache-2.0 | GPL, MPL-2.0, closed source | Compatible with every dependency; includes contributors' patent grants |
| 14 | Distribute only through GitHub Release and Homebrew Cask | Mac App Store | No App Sandbox or review limits, such as on file access; Developer ID and notarization satisfy Gatekeeper |
| 15 | The Frame Graph is pulled as a stream in PTS order | Random access by frame number (VapourSynth's model) | Decoders push, VFR and live streams have no known frame count, and frame numbers mean nothing after a seek. Only a runtime that needs random access converts to it |
| 16 | Merge per-pixel steps into one pass, splitting only before sampling | One pass per step | Intermediate texture traffic is the bandwidth bottleneck; the arithmetic is the same. mpv and libplacebo do this too |
| 17 | GPU work uses compute only | Render passes; both | The driver sets up one context kind per process, the smallest one ([DisplayRuntime](architecture/rendering.md#displayruntime)), and there is one code path. Every render-only feature has a compute replacement. Cost: drawables lose lossless compression |
| 18 | `FlowGraph` decides the drawable's size, format, and color in `DisplayPlan.Output`. The core hands it to `Presenter.apply`; the pipeline draws only into a drawable that matches | The presenter decides from the source; the drawable follows the view at once and an old plan is scaled into it | Golden tests cover the decision and all presenters agree. `DisplayTarget` only describes the screen, so applying a plan never triggers another compile. No frame is drawn with stale geometry before the new plan ([Output color](architecture/rendering.md#output-color), [How window size affects scaling](architecture/rendering.md#how-window-size-affects-scaling)) |
| 19 | The system compositor tone maps HDR by default: the layer is tagged PQ or HLG with EDR metadata, and drawables are `rgb10a2Unorm` | The graph tone maps to `rgba16Float` extended linear (selected with `render.tonemap`) | No extra pass and half the drawable bandwidth; follows system brightness, reference modes, and power saving. `ToneMapping` ensures only one side does it |
| 20 | Separate types for source chroma (`ChromaFormat`) and frame layout (`ChromaSubsampling`) | One enum with an `.unsupported` case, or parsing to `nil` | An unsupported source cannot be mistaken for a layout, and sources can state monochrome, 4:1:1, and unknown as they are |
| 21 | `FlowEngine` negotiates the decoder's output layout from the set the runtime declares: `support` and `make` take `accepting`, like FFmpeg's `get_format` | The decoder decides and the core checks after `make` | `support` rejects a mismatch before a session exists, decoders with several layouts choose from the set, and a new runtime only declares its set ([Decoding](architecture/engine.md#decoding)) |
| 22 | The core selects a presenter and a `DisplayRuntime` as a pair with `DisplayRuntime.accepts`. The runtime makes a `DisplayConnection` per presenter, which owns the GPU resources | Select them separately with implicit compatibility; the presenter owns GPU resources | An incompatible pair is replaced at attach, not found when loading. Each kind of presenter can have its own runtime. The core releases the connection last, on the control plane, so the Render thread never waits for the GPU ([Runtime interface](architecture/rendering.md#runtime-interface)) |
| 23 | Playback speed is a parameter of the data path: `AudioOutput.setRate` and `flush` return at once, and time-stretch runs in the render block | Insert a time-stretch node into the audio graph and restart the engine | A restart takes hundreds of milliseconds on Bluetooth, loses pulled samples, and moves the clock back. Speed 1 still costs nothing extra ([Playback speed](architecture/audio.md#playback-speed)) |
| 24 | `AudioOutput` starts and stops on a serial `DispatchQueue` (`Flow.AudioControl`); the control plane only sets the wanted state | Call it on the main actor; put it in an actor | Device IPC (hundreds of milliseconds to `start` on Bluetooth) blocks neither the UI nor the cooperative pool, and repeated presses merge ([Thread model](architecture/engine.md#thread-model)) |
| 25 | `FlowGraph` decides at compile time whether to write `output` (`DisplayPlan.writesOutput`: with `overlay` and more than one pass); the runtime follows the plan | The plan only marks it reusable and the runtime decides per frame | The pixels are the same, so only cost differs. A fixed choice makes the passes and traffic of each `render` testable ([Structural metrics](benchmark.md#structural-metrics)) and, as in 18, consistent across runtimes. With one pass, recomputing takes less bandwidth than reading `output` back ([Pass splitting](architecture/rendering.md#pass-splitting)) |
| 26 | `CodecID` is an open type using FFmpeg's codec descriptor names | A closed enum of Flow's own | External modules need an open namespace, demuxers must pass codecs on without loss, and authors can look names up with `ffprobe` ([Core protocols](architecture/engine.md#core-protocols)) |
| 27 | Nodes are edited as lists: node types plus instances, one instance list per graph. User shaders are Display Graph types from the user's folder. Hooks that take one node are menus, and a read-only list shows the whole flow | A node canvas with wires; built-in nodes drawn with only the middle editable; a separate shader list with global parameters; one list for both graphs | Both graphs are chains or fixed hooks, so wires would offer nothing. Built-in steps come and go with the source, so drawing them as fixed nodes misleads. Modules and user shaders share parameters, statistics, and bypass. Two lists match the two order semantics of 4, and a Display Graph change does not rebuild the Frame Graph. The lists are object-array Properties, so settings files and MCP can edit them ([Node types and parameters](architecture/rendering.md#node-types-and-parameters)) |
| 28 | VapourSynth runs in Flow's process (`dlopen`), with library validation disabled for the whole app | An XPC helper, the only process with library validation disabled | Simplest: no helper target, IPC, or second signature. Pixel copies are the same either way (2 per boundary), since VapourSynth cannot import external memory. Cost: crashes are not isolated, global state can conflict, and Python cannot be unloaded ([VapourSynth](architecture/modules.md#vapoursynth)) |
| 29 | Third-party modules load in process through a C ABI (`flow_module.h`): a major version plus capability strings | Freezing `FlowModuleAPI` with Swift library evolution; ExtensionKit or XPC; wasm | Any language works. `FlowModuleAPI` can still be refactored, changing only the adapter. Hot paths cost one more function pointer call. Capabilities intersect as strings, so no minor versions are compared |
| 30 | The C ABI's control plane uses JSON; the data plane and media descriptions use structs | C structs or tagged unions for everything | Control plane types are many and change often (`PropertyValue`, `DisplayPlan`): adding JSON keys stays compatible, and the encoding is that of `settings.json` and MCP. The data plane must not allocate |
| 31 | Optional effects are official modules, built with the SDK in another repository | All built in under `Modules/`; one repository per module | The app does not grow for shaders and models few people use (Anime4K's metallib alone is 2.6 MB), and each is released on its own. The SDK gets real users, who find its defects. Conversion, tests, and CI are shared. The price: during ABI 0 they must follow Flow, checked by CI against `main` |

---

## Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| Interfaces drawn in the wrong place | Implementations work around them, or they abstract too much | The Swift interfaces promise no ABI and can be refactored at any time. An official feature that `FlowModuleAPI` cannot express is an interface defect. `FrameRuntime` has two implementations, `VSRuntime` and `Metal4DisplayRuntime` |
| Bluetooth or AirPlay reports a wrong output latency | A/V out of sync | Latency is queried again after a device change |
| FFmpeg security (malformed files) | Crash or exploit | Follow upstream security fixes; build only the needed demuxers and decoders, and no protocols |
| A node or user shader is too slow | Stutter, dropped frames | GPU time per pass is sampled. A node that keeps taking longer than a frame shows is bypassed and retried later; playback continues ([Compilation](architecture/rendering.md#compilation)) |
| Library validation is disabled for the whole app | Dylibs signed by other teams can load; weaker protection against dylib injection | Hardened Runtime stays on, so `DYLD_*` variables are ignored. Flow calls `dlopen` only on the VapourSynth from settings or Homebrew and on external modules the user installed or passed with `--module` |
| External modules run in-process | They can crash or hang Flow, or read data with its permissions | A confirmation before installing explains the permissions. A module that crashes while loading is disabled; for a crash while running (reported by MetricKit) Flow offers to disable it; after repeated launch crashes it offers safe mode ([Recovery](architecture/modules.md#recovery)) |
| License violations (dependencies, built-in shaders) | Flow cannot be distributed | Review against `THIRD_PARTY_NOTICES.md` first. No GPL (except code whose exception allows other terms, such as glslang's Bison-exception-2.2), AGPL, or non-commercial terms. Built-in shaders and ported code need permissive licenses. libplacebo and mpv are references for behavior only; port no code from them |
