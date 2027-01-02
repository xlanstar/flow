# Modules

> The module model, the Module API, and how each module works. Overview in [`architecture.md`](../architecture.md).

## Module model

Every built-in implementation (decoders, runtimes, outputs) is a first-party module: its source is in `Modules/`, it links statically into the app, and the composition root assembles it. Modules from outside the app are [external modules](#external-modules).

```swift
// Packages/Composition/Sources/FlowComposition/FlowModules.swift: the only place that names implementations
@_spi(Benchmark) public enum FlowModules {
    public static let all: [ModuleEntry] = [      // in preference order
        ModuleEntry(FileModule.self),
        ModuleEntry(NetworkModule.self),
        ModuleEntry(FFmpegModule.self),           // to replace one: this line, its import, and the package dependency
        // ...
    ]
    static func external(...) -> [ExternalModule]   // the sources of external modules
}
```

- **`FlowPlayer`** (`FlowComposition`) assembles the component store, controller, module host, session, and settings files. Its public API has no Kernel types, and neither it nor the app knows which presenter is used: the video view comes from `PresenterFactory.makeSurface()`. Initializers that pick modules, `EngineConfiguration`, or required kinds, and `FlowModules` itself, are `@_spi(Benchmark)`. Benchmarks assemble the same `FlowPlayer`, so they measure what ships.
- **`ModuleEntry`** makes a module from its type, or from a closure when it needs run-time data. Making one cannot throw; a failure is thrown by `activate` and kept in `ModuleHost.Status.failure`.
- **Replacing**: implementations of one interface are interchangeable. A module that depends on a runtime is replaced together with that runtime.
- **`ComponentStore`** keeps every component with its owner, by the protocol it was registered as. Runtimes are unique by `RuntimeID`; registering one twice throws `RegistrationError.duplicate`. It notifies observers after every registration, revocation, and order change.
- **Preference order**: components of a kind are tried in the order of their modules, then of registration (see [Decoding](engine.md#decoding)). Built-in modules keep the order of `FlowModules.all`; external ones go where their placement says.
- **Required kinds** are defined per component kind, not per module. `ComponentKind.required` is media source, demuxer, video decoder, presenter, and display runtime. Without an audio decoder, audio output, subtitle decoder or renderer, or image renderer, only that track or feature is missing (see [Playback rules](../codecs.md#playback-rules)).
    - A module that fails to activate is logged and left inactive. `FlowPlayer` throws `ModuleHostError.missingComponents`, with each module's reason, only if a required kind has no provider.
    - Disabling the only provider of a required kind throws `.wouldLeaveMissing`, and the module stays active.
- **In process**: modules use no ExtensionKit or XPC, so they have full SwiftUI, direct framework calls, and a hot path without overhead. User scripts (VapourSynth's Python, `.vpy`, and plugins) run in Flow's process too, so a crash in them is not isolated ([ADR 28](../architecture.md#decisions)).
- **Library validation**: the app is signed with `com.apple.security.cs.disable-library-validation`, so it can load dylibs Flow did not sign: Homebrew's and external modules. Hardened Runtime stays on, and `DYLD_*` variables are ignored.

> There is no JavaScript scripting: it would add a runtime to ship and maintain.

### Enabling and disabling

`FlowPlayer` does not expose `ModuleHost`; frontends use Properties of `PlayerAPI` (see [`properties.md`](../properties.md#modules)).

- **Identity**: `FlowModule.id` is a stable string, `dev.lanstar.flow.<name>` for first-party modules, which own that prefix. Renaming a type does not affect settings.
- **Properties**: the composition root registers the read-only `modules.list` (`PlayerModule`) and the savable `modules.disabled` (module ids). The core does not read them.
- **Launch**: `FlowPlayer` applies `settings.json` synchronously, then activates the modules not in `modules.disabled`, built-in ones first. If a required kind is still missing, it tries the disabled modules, built-in ones first again, and keeps only those that provide it. So an external module disabled after a crash is loaded only if no built-in module can stand in.
- **Changes**: when `modules.disabled` changes, modules are enabled first and disabled after, so the result does not depend on order, e.g. when swapping two providers of a kind. A disabled module that is the only provider of a required kind stays active, with `onlyProviderOf` telling which kinds, until another module provides them.
- **Settings file**: a module's Properties exist only while it is active. After each change the last parsed `settings.json` is checked again, without reading or applying it: a savable Property takes the file's value when it is registered (see [Commands and Properties](player-api.md#commands-and-properties)).
- **Settings window**: the Modules page writes `modules.disabled`. The toggle of a required module is locked with the reason, and that of a module that needs a restart is locked too. The page then offers Restart, which opens Flow again only after the old process has exited: two at once would compete for devices and the MCP port.

**While playing**, a change of the registered components queues one reselection in the media's `PipelineCommandQueue`, in order with fallbacks, format changes, and subtitle switches; changes made before it runs are handled together, and those made while loading, once the load ends. Each component becomes the one a load would choose now, skipping implementations that failed for this media. So disabling a module in use switches to another, and enabling it again switches back. Components that would stay the same are not rebuilt.

| Kind | How it is replaced |
| --- | --- |
| Media source, demuxer | No replacement in place. If another could be chosen, the media is opened again in the background. If the choice differs, it is loaded again from the position (a seek's target, or the start once `ended`), keeping `sub.track`, `playback.paused`, and the media's Properties; the state passes through `loading`, and `fileLoaded` is emitted. If opening fails, playback goes on while the current ones are still registered, else it fails |
| Presenter, display runtime | Made or paired again on the same surface as in a load (see [Runtime interface](rendering.md#runtime-interface)), then decoded again from the position, also while paused. The video decoder is chosen again if the new runtime does not take its layout or holds more frames; the Frame Graph is built again |
| Video and audio decoder | Like a fallback (see [Decoding](engine.md#decoding)), but the old one does not count as failed |
| Audio output | Like a format change: new output, PCM ring, and decoder (see [Audio graph](audio.md#audio-graph)). If only the decoder differs, only it is replaced |
| Subtitle decoder, renderer | The track is played again with the factories registered now (see [Track selection](subtitles.md#track-selection)) |
| Image renderer | A running thumbnail request finishes with the old components; the next opens with the current ones (see [Thumbnails](engine.md#thumbnails)) |

An optional kind left without an implementation turns its track or feature off: audio stops while video goes on, and subtitles turn off, also in `sub.track`. After the module is enabled again, audio returns at the next load, and subtitles at the next load or track switch.

### External modules

A source of external modules describes each as an `ExternalModule` (`FlowModuleAPI`: id, name, version, source, placement, and closures to make and retire it), so it does not depend on the Kernel.

- **Adding**: at launch they are added before activation and activated after the built-in ones, so none can take a built-in runtime's id first. One installed while Flow runs is added and activated at once, without a restart. A duplicate id, and an id with the prefix `dev.lanstar.flow.`, is refused.
- **Never removed**: a Swift image cannot be unloaded safely, and two versions of a module cannot be loaded together. Uninstalling or updating retires the module: it is deactivated for good, and `PlayerModule.needsRestart` says that a restart completes the change. If it is the only provider of a required kind, it stays until another provides it. Once it is inactive its source releases what loading created; quitting Flow does not run that.
- **Safe mode**: holding Shift at launch, or `--safe-mode`, adds no external module and leaves `modules.disabled` alone (see [Recovery](#recovery)).

Third-party modules load in process through a C ABI, so any language works. Authors read [`module-sdk.md`](../module-sdk.md); the header `flow_module.h` states the rules of each function.

- **Parts**: `SDK/abi/flow_module.h` is the ABI. `FlowModuleSDK` (`Packages/ModuleSDK`) is the Swift SDK for authors, `FlowModuleFormat` (`Packages/ModuleTools`) reads and validates manifests and `.flowmodule` files, and `FlowExternal` (`Modules/External`) lists, installs, and loads modules and wraps their vtables as `FlowModuleAPI` protocols. When `FlowModuleAPI` is refactored, only these adapters change.
- **Sources**: the active version of each module in `Installed Modules/` (see [Locations](../settings.md#locations)), in the order they were added, then the bundles given with `--module <dir>` (repeatable, for that run only, replacing an installed module with the same id). Listing them reads only manifests and receipts.
- **Entry point**: one symbol per ABI major, `flow_module_v<major>`. Flow calls the newest it supports, once per process, on the main thread. `FLOW_MODULE_ABI_MAJOR` is independent of Flow's version and changes only when the ABI breaks; the manifest's `abi` names it. Major 0 is a preview that may change in any release.
- **Capabilities**: features are strings, `<domain>.<component>[.<feature>]`. Flow lists its own in `FlowHost`, the module those it uses in `FlowModule.uses`, and only components both list can be registered; others return `FLOW_ERROR_INCOMPATIBLE`. A module whose manifest `requires` something Flow lacks is not loaded. Names starting with `x-` carry no stability promise.
- **Structs** start with `uint32_t size` and only gain fields at the end; the reader takes fields past `size` as zero. The header uses only fixed-width types, `FlowStr`, `FlowTime`, CF and Metal objects, and external standard values (FourCC, H.273, FFmpeg codec names), and compiles as C11, C++, and Objective-C. Metal objects are borrowed (+0). Control-plane values such as descriptors, node contexts, and Properties are JSON; the data plane and media descriptions are structs.
- **Ownership and threads**: arguments are valid only during the call, and CF objects follow the CF rules. Swift errors and C++ exceptions never cross the boundary. Each function has the thread and blocking rules of its counterpart in `FlowModuleAPI`.
- **Loading**: a binary is loaded with `dlopen(RTLD_LOCAL)` only when its module activates, on the main thread; a disabled module is not loaded unless it is tried for a missing required kind. The image and the entry point's result stay until the process ends, and later activations only call `FlowModule.activate`. After a module is retired, Flow calls `FlowModule.destroy` once, on any thread, when it has let go of every factory, object, and `FlowRef`; CF objects such as pixel buffers may outlive that.
- **Components**: media sources, demuxers, and video, audio, and subtitle decoders are registered as factories. Ids share one namespace with Flow and other modules, so each must start with the module id and a dot. Registering after deactivation returns `FLOW_ERROR_REVOKED`. A refusal says how to fix it, e.g. which side lacks a capability. If a registration fails, the module keeps the factory.
- **Data plane**: `FlowRef` counts references to a module's buffer, and `Packet.owner` passes it to the decoder unchanged. Frames and PCM go straight to the sinks. Nothing is allocated except by `ref_make` and for copied subtitle events (`DataPlaneAllocationTests`). A frame that is not an IOSurface-backed buffer in the output format is dropped and logged.
- **Host**: `FlowHost` offers the module id, a log under that id, error messages, `ref_make`, `storage_directory` (`ModuleContext.storage`), and `resources_directory` (the bundle's `Contents/Resources/`; fails if there is none).
- **Properties** (`vocabulary.property`): a JSON descriptor registers a Property of the module's own, revoked when it is deactivated. Nodes read it through their descriptor, so a registered node can have a switch or a strength like `render.sharpen`. Commands, key bindings, and access to other Properties are not in the ABI.

**Display Graph nodes** (`display.node`) have a JSON `descriptor`, `configure`, and an interface per runtime; an unknown runtime returns `FLOW_ERROR_INCOMPATIBLE`.

- **`metal4`** (`display.node.metal4`): the node encodes into Flow's compute encoder. The pass is built on the stack, so Flow allocates nothing on the Render thread. If `prepare` fails, that instance fails `configure` from then on and only it is skipped; it is not tried again.
- **Samplers** (`display.sampler.metal4`): `prepare` returns a `[[visible]]` function, which Flow links statically into `flow_display`, as for its own samplers (see [DisplayRuntime](rendering.md#displayruntime)). The function must be the same for the same node id and entry arguments, because pipelines are cached by them until the process ends. Metal does not check signatures when linking, so declare the function with `FLOW_SAMPLER`, which checks at compile time. A pipeline state that fails to compile drops all nodes from that pipeline.
- **State** (`display.node.state`): `configure` can return the plan's own state, which each frame of that plan receives. It is released on the main thread after the GPU has finished with it and before the node's `destroy`.
- **Release**: a node may be called after deactivation, until `destroy`, which runs on the main thread. The Render thread may drop the last reference, so the adapter pushes a preallocated entry to a lock-free stack that a main run loop source empties: no allocation and no lock in Flow's code.

**Node types** (`node.type`) offer nodes users add to a list, on the runtime `metal4` (see [Node types and parameters](rendering.md#node-types-and-parameters)). Title, graph, and parameters are read once at registration; invalid parameters are refused with the reason, and `file` parameters are not accepted.

- **`make`** runs off the main actor, may block, and may run concurrently. It gets normalized arguments and adds its nodes through a sink valid only during the call. The Frame Graph makes its entries again each time it is built.
- **`update`** is optional and for the Display Graph only. It runs on the main thread and answers whether the existing nodes take the changed arguments.
- **Frame Graph nodes** (`frame.node`, `frame.node.metal4`): `prepare` runs once per segment and returns the output's size, layout, color, and frame rate; HDR metadata and geometry stay the input's. `encode` runs at most once per output frame. The segment is the one built-in nodes use (see [Metal](#metal)) and owns the IOSurfaces, commits, GPU waits, and times; the adapter allocates nothing per frame. If `prepare` fails, the segment is skipped.
- **Neighboring frames** (`frame.node.window`): one capability for the node's window, passing input frames on, `position`, and a higher frame rate, as none is useful alone. Flow reads the window once, when the node is added, and refuses a node that has one without the capability. A module built before it has the smaller struct, so its window reads as none. The pass has the window's frames with their `index` also for a node without a window.

#### Recovery

When an external module crashes Flow, the next launch disables it or tells the user. `FlowPlayer.crashNotices` hands each `CrashNotice` to the app, which shows them one alert at a time.

- **While loading**: before `dlopen` and `activate`, the module and process ids are written to `Installed Modules/.loading` and synced; the file is removed when they return or throw. If a normal launch finds it and that process has ended, the module is added to `modules.disabled` (for this run only if the file cannot be written), and the user is told.
- **While running**: Flow subscribes to MetricKit on a background thread, which delivers crash reports of past runs. `metrickitd` serves only apps signed with a developer certificate, not ad hoc builds.
    - Flow looks at the top 10 frames of the crashed thread, down to the first in Flow's own code: a crash inside Flow code the module called is not blamed on the module.
    - The first binary UUID there that belongs to exactly one installed module names the culprit. A dylib several modules ship does not count. Only active versions are compared, never `--module` ones.
    - The user is asked before the module is disabled. This comes before the offer of safe mode, whose restart would lose the report: MetricKit delivers each only once.
- **Repeated crashes**: each launch records itself in `Installed Modules/.launches/<pid>` until it has run 10 seconds or quits. A record whose process has ended is a crash. After two in a row, with external modules present, not already in safe mode, and no module disabled for crashing while loading, Flow offers to restart in safe mode.

Launch records and crash reports exist only when there is an `Installed Modules/` folder. Records of another Flow that is still running are left alone.

#### Installation

`ExternalModuleInstaller` (`FlowExternal`) installs; `FlowComposition` wraps it as `ModuleInstaller` of `FlowSettingsAPI`, which modules cannot see (see [Layers](packages.md#layers)).

Installing has two steps: `prepare` extracts and checks a `.flowmodule` (a file, a GitHub URL, or an entry of [Community Modules](#community-modules)) in the background, then, after the user confirms, `install` puts it in place or `cancel` discards it.

1. Extract to `Installed Modules/.staging/<pid>-<uuid>.bundle/`. The archive is refused if an entry is absolute, contains `..`, repeats another, or lies under a symlink, or if any byte belongs to no entry. The SHA-256 is computed on the way.
2. Validate the bundle as `flow-module verify` does, and check that a module named in `placement` is present, since it could never be added otherwise. Then ask the system about each dylib with `fcntl(F_CHECK_LV)`, so its assessment runs here rather than on the main thread at the first `dlopen` (25 ms, or 330 ms with 64 MiB of resources).
3. On `install`, remove `com.apple.quarantine`, because Gatekeeper may refuse quarantined code that is not notarized. Then rename to `<id>/<version>/` and write `receipt.json`. The same version already there, possibly loaded, moves to `.staging/` first.
4. Add a new module at once, or retire the one with the same id, so the new version loads after a restart. Safe mode does neither and does not check `placement`; the module loads at the next normal launch.

- **`receipt.json`** holds `active` (the version loaded), `source` (`file`, `github:<owner>/<repo>`, or `catalog`), the file's `sha256`, and `added` (the first install, kept across updates).
- **Uninstalling** retires the module, removes the version, and keeps only `source` in the receipt.
- **Data**: a module's folder in `Modules/<id>/` survives disabling and uninstalling. If it holds files and the receipt names another source, the confirmation warns that the new module will read them.
- **Cleanup**: each launch removes staging entries of processes that have ended and versions that are not active.
- **GitHub URLs**: a repository, `/releases/tag/<tag>`, `/tree/<ref>/<path>` (a module's folder; a branch name with `/` cannot be told from the path), or a `.flowmodule` download. The version comes from the file name `<id>-<version>.flowmodule`, not the tag. A repository is searched in its 100 most recent releases, without drafts and prereleases, for the newest version of its only module; more than one id is an error. User-facing forms are in [Publish](../module-sdk.md#publish).
- **Only frontends install**: the Modules page (Community Modules, the Add menu, or a drop), opening a `.flowmodule` (Finder, the Dock, `open`, `flow-module install`), and a `flow://install` link. There is no Command or Property for it. MCP, `flow`, and `flow://open` cannot install; a `.flowmodule` given to them only shows an error.
- **`flow://install?id=<id>`** is the Install button of the page `/modules`. Any web page can open such a link, so it names only the id of a module in [Community Modules](#community-modules), never a URL; Flow downloads what the list pins, and the user confirms as usual. A link does not replace an install in progress, so the module in the confirmation cannot change as the user clicks.
- **Confirmation**: a sheet on the Modules page shows whether this installs, updates, downgrades, or reinstalls, with version, source, id, what the module requires and provides, and any order other than last. It warns that modules are not signed and run with Flow's permissions, and when the installed version came from another source. A download shows progress and can be cancelled.
- **Check for Updates** asks each `github:` repository once and offers the newest version of each module. A repository that is gone (404) or has no asset for the module is skipped and logged; any other error stops the check. Installing an update takes the same steps.

#### Community Modules

`community/modules.json` lists community modules reviewed by pull request, each pinned to one `.flowmodule` by SHA-256. Its fields and how to submit are in [Module development](../module-sdk.md#community-modules).

- **Publishing**: the website build checks the schema and publishes `https://flow.lanstar.dev/modules.json` and the page `/modules`. CI's `catalog` job runs `flow-module catalog lint`.
- **Reading**: the list is revalidated by ETag against the cache `~/Library/Caches/dev.lanstar.flow/community-modules`. If the request fails or the answer does not parse, the cached copy is used. Unknown keys are ignored, entries that do not parse are skipped and logged, and only modules of an ABI this Flow supports are listed.
- **Installing**: a download is extracted only if its SHA-256 matches, and its manifest must have the id and version listed.
- **Updating**: a module installed from the list updates only from the list; one from another source never does, even if it is listed.
- **Modules page**: merged with `modules.list` by id. The list is read again each time the page appears, keeping the entries shown meanwhile.

#### Official modules

Modules Flow maintains but does not ship are in [`xlanstar/flow-modules`](https://github.com/xlanstar/flow-modules), built with the SDK like any third-party module and installed through [Community Modules](#community-modules). They release on their own and keep the app small: Anime4K's metallib alone is 2.6 MB.

- **What goes where**: `Modules/` holds what Flow is incomplete without, or what needs abilities the SDK lacks. Optional effects or those of a particular style, such as Anime4K and ArtCNN, go to `flow-modules`. If third parties could use an ability the SDK lacks, add it to the SDK instead of building the effect in.
- **Ids** are `dev.lanstar.<name>`; `dev.lanstar.flow.` is reserved for built-in modules.
- **Releases**: each module has its own, tagged `<name>-v<version>`, after which its entry in `community/modules.json` is updated.

#### SDK

`Packages/ModuleSDK` depends on no other Flow package and uses no `unsafeFlags`, which SwiftPM refuses in versioned dependencies. Authors reference it with SwiftPM and link it statically. How to use the SDKs and tools is in [`module-sdk.md`](../module-sdk.md); this section is about how they work and are kept in step.

**Swift SDK** (`FlowModuleSDK`)

- Its protocols are designed from `flow_module.h`, with names and concepts like `FlowModuleAPI`'s, but it has its own value types, so refactoring `FlowModuleAPI` does not touch it. It covers every capability of the header. The SDK's `ModuleHost` is `FlowHost`, unrelated to the Kernel's.
- The entry point is a plain `@_cdecl("flow_module_v0")` function that calls `FlowModuleSDK.entry`, not a macro, so authors need not build swift-syntax.
- Factories name what they make with an associated type, and generic bridges build the vtables, so the data plane passes no existentials. `encode` reads the C pass in place and allocates nothing. Writes to uniforms are checked for range and alignment and trap when wrong.
- **Module alias**: every Swift module links its own copy of the SDK, whose classes are registered in the ObjC runtime by name. With equal names, each further module makes the runtime warn "implemented in both" for every SDK class, lookups by name find only the first copy, and activation is slower. The template therefore renames the SDK with SwiftPM's `moduleAliases` to `FlowModuleSDK_<id>` (`.` becomes `_`, `-` becomes `__`); sources still `import FlowModuleSDK`. A module built without the alias still loads.
- **`FlowMetalLibrary`** is a build tool plugin that compiles a target's `Shaders/*.metal` into the resource `<target>.metallib`, with the Shader ABI headers on the include path. The target must `exclude` `Shaders`, or SwiftPM compiles them too. Unlike Flow's own plugin it does not use `-Werror`: warnings of a newer compiler must not break published modules. Without the Metal Toolchain it prints the command that installs it.
- **`FlowModuleSDKTesting`** is a fake host. It drives a module through the C ABI with Flow's rules and wording, runs nodes on the GPU, and checks that `encode` fills the output and allocates nothing, so authors can test without Flow.

**Rust SDK** (`SDK/rust`)

- `flow-module-sdk-sys` holds bindings generated by bindgen and committed, so authors need neither bindgen nor libclang; a test generates them again and compares. `flow-module-sdk` is the idiomatic API, with traits like the Swift protocols. Metal objects are `objc2-metal` types, which it re-exports.
- **Panics** are caught in every callback, which then fails with the message or returns a default.
- **Threads**: trait bounds state the header's rules. Factories, media sources, and nodes are `Send + Sync`; the objects factories make are `Send` and called one at a time. A demuxer hands out its canceller separately, so it can run beside other calls.
- **Validity**: Flow's objects passed to a demuxer or video decoder share a flag with the bridge. After `destroy`, reads and opens fail with `FLOW_ERROR_REVOKED` and other calls do nothing. `make_reference` and `share_bytes` panic outside a call from Flow; a module's own threads use the `unsafe` `*_unchecked` variants and must ensure that Flow still holds an object of the module.
- Its `testing` feature has a fake host too, which does not run the GPU.

**Shader ABI headers**: `Packages/ModuleSDK/Shaders/Include/Flow/` is a copy of `FlowMetal`'s (see [Metal](#metal)). `FLOW_SHADER_ABI_MAJOR` is about source compatibility only and has nothing to do with the SDK's version. At run time, only `FlowFrameInfo` matters, which only gains fields.

**`flow-module`** (`Packages/ModuleTools`) is the authors' command-line tool; `flow-module help <command>` lists its options.

- `init` writes a project from the templates in `SDK/swift-template/` and `SDK/<lang>/template/`. The build tool plugin `EmbedSDKFiles` embeds them and the Shader ABI headers in the executable, and the conformance scenarios in the runner, so neither needs a checkout.
- `build` detects SwiftPM, Cargo, or CMake, builds one arm64 release dylib, compiles shaders, and packs it with the resources of the SwiftPM product's targets. It strips local symbols from the packed copy (Anime4K went from 1.30 to 0.71 MB) and keeps them in a `.dSYM` with the same UUID. `pack` does not strip, since its input may be a debug build. Both sign every dylib ad hoc and then check the result as `verify` does.
- `verify` and the installer share `ModuleArchive` and `ModuleBundle.validate`, against `HostSupport.flow`, the ABI and capabilities of the same Flow version. `FlowExternalTests` checks that it agrees with the loader.
- `test` runs `flow-module-conformance`, a separate executable because it depends on `FlowExternal`. It ships as one file, without `FlowMetal`'s resource bundle, so it runs nodes without Flow's shader library.
- Exit codes: `0` success, `64` wrong arguments, `1` any other failure.

**Versions**

- `Packages/ModuleSDK/VERSION` and `SDK/rust/VERSION` are SemVer. The major is `FLOW_MODULE_ABI_MAJOR`, the minor grows with new capabilities or products. `scripts/check-sdk-version.sh` (prek) keeps the templates, the tool, and the crates at these versions.
- A change of `Packages/ModuleSDK` on `main` is pushed with `git subtree split` to [`xlanstar/flow-module-sdk`](https://github.com/xlanstar/flow-module-sdk) and tagged if the version is new; published tags never move. A change of `SDK/rust` publishes the two crates to crates.io if they lack that version.
- Files both SDKs publish are copies: edit only the originals, which `SDK/copies.txt` lists, and run `scripts/sync-sdk-copies.sh`. prek compares them.

**Layout and tags**

- `SDK/abi/layout.json` records each struct's tag, size, alignment, and field offsets, as clang lays them out. `scripts/check-abi-layout.sh` (prek) compares it with the header and with the previous commit: `FlowStr` and `FlowTime` never change; other structs only gain fields at the end within one ABI major, and `FlowFrameInfo` across majors too.
- A struct with `size` is tagged with a layout revision, `typedef struct FlowHost_r1 { ... } FlowHost;`, which grows whenever its size changes; the typedef name stays. Swift names an imported struct after its tag and shares its type metadata across the whole process. With one tag for two layouts, generic code in one image would use the other's size and read or write out of bounds. Module aliases do not help. Equal sizes are harmless. C and C++ must use the typedef name. `SDKModuleTests` loads Swift modules built with both layouts into one process.

**Conformance**

`flow-module-conformance` runs the scenarios of `SDK/conformance/scenarios/` through Flow's loader. General scenarios, which any module must pass, are the default (listed in [`flow-module test`](../module-sdk.md#flow-module-test)). `--spec` runs those of the standard example module in `SDK/conformance/SPEC.md`, for SDK authors.

- Each scenario runs in its own process on a fresh copy of the bundle, because an image's entry point runs only once. A crash, or 60 seconds without an end, fails only that scenario.
- Scenarios run in parallel, except that only one uses the GPU at a time: Metal's driver alone takes about 170 MB per process.
- `encode` runs twice: first with Metal's API and shader validation, then without it to count allocations, since validation allocates in every call.
- When an activation fails unexpectedly, later scenarios that activate are skipped. A scenario or step is also skipped if the module does not use its capabilities, and node scenarios without a Metal 4 GPU.
- The standard example exists in C with Objective-C nodes, in Swift, and in Rust. CI checks each language in a job of its own. `FlowModuleCLITests` creates, builds, packs, and verifies the templates of all four languages.

**Release**: `flow-module` and `flow-module-conformance` are released with Flow and carry its version, notarized in `flow-module-<version>.zip` and installed by a Homebrew formula (see [Installation](../installation.md#flow-module)). The runner is signed without library validation, since it loads modules signed ad hoc.

## Module API

`FlowModuleAPI` defines it. Modules may also use `FlowMedia` (media value types) and `FlowDiagnostics` (logs, signposts, counters).

```swift
public protocol FlowModule: AnyObject, SendableMetatype {
    /// Stable, e.g. dev.lanstar.flow.ffmpeg; modules.disabled keeps it
    static var id: String { get }
    /// Display name, e.g. FFmpeg
    static var name: String { get }
    init()
    /// Register everything here; deactivating the module revokes it all
    @MainActor func activate(_ context: ModuleContext) throws
    @MainActor func deactivate()
}

@MainActor
public struct ModuleContext {                   // all tagged with this module
    let components: any ComponentRegistry       // factories, runtimes, nodes, node types
    let vocabulary: any VocabularyRegistry      // Properties, Commands, default key bindings (player-api.md)
    let player: any PlayerAPI                   // Commands, Properties, events (player-api.md)
    /// A registry the host may not provide; throws RegistrationError.unavailable
    func registry<Registry>(_ type: Registry.Type) throws(RegistrationError) -> Registry
}

extension ModuleContext {                       // through registry(_:)
    var ui: any UIRegistry                      // views, importers, file lists (FlowModuleUI, see "Module UI")
    var storage: any ModuleStorage              // the module's own files
}
```

```swift
try context.components.register(VTVideoDecoderFactory())
```

- **Any combination**: one module may register several kinds and use the player API.
- **Components**: `ComponentRegistry` has one `register(_:)` per kind, chosen by type. A type that conforms to two of them is passed `as any ...`. A duplicate id of a runtime, node, or node type throws `.duplicate`. Nodes and node types can be registered and unregistered at any time, and the media playing is compiled again (see [Hook Points](rendering.md#hook-points)).
- **Names**: `XRegistry` is the protocol modules register with, `XRegistrar` the implementation bound to one owner, which can be revoked, and `XStore` holds the registrations of all owners.
- **Optional registries**: `registry(_:)` finds what a host may leave out, and what `FlowModuleAPI` cannot name without depending on it, such as a UI registry; the target that defines the registry adds the accessor. The composition root supplies these and the vocabulary for each activation.
- **Storage**: `ModuleStorage.directory()` is the module's own folder, for files such as imported scripts and shaders; settings are savable Properties instead. The folder is `~/Library/Application Support/dev.lanstar.flow/Modules/<id>/`, made on the first call, so activating a module touches no disk. Ids that differ only in case share a folder on a default APFS volume. Players made by Benchmarks have none, and `storage` throws `.unavailable`.
- **Deactivation** revokes everything the module registered, in every registry. A context the module kept then throws `.revoked`. Media playing moves to other implementations (see [Enabling and disabling](#enabling-and-disabling)). The module keeps its place, so enabling it again restores the preference order.
- **Testing**: `RecordingComponentRegistrar` (`FlowTestSupport`) records what a module registers, with a temporary storage folder. Pass its `context` to `activate`; no Kernel is needed.
- **Stability**: it is built with the app, so it has no stable ABI and is refactored freely.

### Module UI

`FlowModuleUI` (`Packages/ModuleUI`) is the UI contract modules and frontends share. It imports SwiftUI, so it is not in Core (see [Imports](packages.md#imports)).

A module registers a closure that makes a view, under a name unique in the module, at one of these placements. Frontends call it only when they show the view, and make none if no module registered one.

| Placement | Where it shows |
| --- | --- |
| `tab` | A page of its own in the settings window's sidebar, after the built-in pages. Large settings, such as a script editor, belong here: the main window is only for video |
| `settingsPanel` | A section of the Modules page |
| `menu` | A submenu of the Modules menu, whose content is its items. The menu is hidden while empty |
| `osd` | Over the video while media is open, under the controls, filling the video area. It takes no clicks; dragging and double-clicking still reach the video |

- **`NSView`**: a module that can offer only an `NSView` registers it with `nsView:`; frontends show it like any other view.
- **Settings**: views on settings pages save with the environment value `saveSetting`, which writes `settings.json` as the built-in pages do; `PlayerAPI.set` changes only the running value. Where it is `nil`, show the setting read-only.
- **File importers**: a `.file` parameter of a node type takes only names of imported files. `NodeFileImporter` copies the file the user chose into the module's storage and returns its name; there is one per node type and parameter. Only frontends call it, so MCP, the CLI, and `flow://` cannot import a path. `render.node-types` is updated after an import; a module's view that changes the files itself calls `nodeFilesChanged`.
- **File lists**: a module whose imported files are each a node type, such as user shaders, registers one `ModuleFileList` to list, import, and remove them, and optionally to show their folder in Finder. The settings window writes the types to `render.display-nodes` (see [Settings window](../settings.md#settings-window)). Why a file gives no nodes is in the statistics.
- **Order and revocation**: `FlowPlayer.moduleViews` lists the views in the modules' preference order, then by registration. A deactivated module's views close at once and return to their place when it is enabled again.

The app does not import `FlowModuleUI`; it only passes the catalog to `FlowUI`.

## Module list

In preference order; `FlowGLSL` is a library, not a module.

| Module | Registers | Notes |
| --- | --- | --- |
| `FlowFile` | Media source `file` | Local files |
| `FlowNetwork` | Media sources `http`, `https`; `dav`, `davs`; `smb` | See [Network](#network) |
| `FlowFFmpeg` | Demuxer; video (software), audio, and subtitle decoders | See [FFmpeg](#ffmpeg) |
| `FlowVideoToolbox` | Video decoder (hardware) | Formats in [`codecs.md`](../codecs.md#video), VP9 and AV1 in [Decoding](engine.md#decoding). Reorders frames by picture order count and corrects PTS. Warms up in the background when activated; thumbnail sessions are not realtime, so they yield to playback |
| `FlowDav1d` | Video decoder (software) | See [Dav1d](#dav1d) |
| `FlowAVAudio` | Audio output | See [`audio.md`](audio.md) |
| `FlowCoreAudio` | Audio output, passthrough only | Exclusive Core Audio HAL output, see [Passthrough](audio.md#passthrough) |
| `FlowMetal` | Runtime `metal4` (Display Graph, thumbnails, Frame Graph) and a presenter | See [Metal](#metal) |
| `FlowEffects` | Scalers, sharpening, `render.sharpen` | See [Effects](#effects) |
| `FlowUserShaders` | A Display node type `user-shader.<file name>` per imported shader | See [UserShaders](#usershaders) |
| `FlowLibass` | Subtitle renderer | See [Libass](#libass) |
| `FlowVapourSynth` | Runtime `vapoursynth`, node type `vapoursynth.script`, `vapoursynth.path`, a settings page | See [VapourSynth](#vapoursynth) |
| `FlowSVP` | Node type `vapoursynth.svp`, SVP Manager's socket, a settings page; only with SVP installed | Depends on `FlowVapourSynth`, see [SVP](#svp) |
| `FlowGLSL` | Nothing | Compiles GLSL to MSL for `FlowUserShaders`, see [GLSL](#glsl) |

### Network

HTTP(S) uses URLSession, with one uncached session per source. `open` sends nothing; `connect()` asks for the file from byte 0 and waits for the response.

- **Seeking** needs a length and range support: a 206 response, or a 200 with `Accept-Ranges: bytes`. Otherwise `playback.seekable` is `false`, and a container that reads backwards starts again from the beginning. Requests ask for the `identity` encoding, so offsets are the file's bytes.
- **Reading**: the body arrives through a lock-free ring whose only consumer is the Demux thread (see [Thread classes](engine.md#thread-classes)). 256 KiB behind the read position are kept, so probing and container headers that step back cause no request. Up to 512 KiB ahead is read through; anything farther starts a new range request.
- **Back pressure**: the request is suspended at 16 MiB of unread data (or three quarters of the ring's 4096 chunks, for slow connections with small ones) and resumed at 12 MiB (half the ring), so a paused player does not download the whole file.
- **Retries**: a dropped or unreachable network, 30 seconds without data, 408, 429, 5xx, or a short body asks again from the read position. The delay starts at 0.5 s and doubles up to 8 s. Reading fails after 5 retries without data. `connect` retries only a dropped connection, so a wrong host or a 404 fails at once. Late data only pauses playback.
- **Cancelling**: `cancel()` wakes a waiting `connect` or read, which then throws (see [Interruption](engine.md#interruption)).
- **Errors** shown to the user use the system's wording; logs use English (see [Errors](player-api.md#errors)).
- **Plain `http`** is allowed with `NSAllowsArbitraryLoads`.
- **WebDAV**: `dav` and `davs` URLs, as GNOME and Kodi write them, are read as `http` and `https`; reading a file needs only range requests. The source keeps its original URL, against which relative URLs resolve.
- **Authentication**: the user and password in a URL are not sent with the request. They answer the server's challenge (Basic, Digest, or NTLM) once; without them or with wrong ones, the 401 fails the open.

#### SMB

`smb://[domain;][user[:password]@]host[:port]/share/path` is read in process with libsmb2 (SMB 2 and 3). The share is not mounted: a kernel read of a mounted share cannot be interrupted. `libsmbclient` is GPLv3. libsmb2 is LGPL and built as a dynamic framework by `scripts/build-libsmb2.sh` (see [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)). Login is NTLMSSP only; Kerberos would load two more frameworks at every launch. Without a user, Flow logs in as `Guest`. A URL that names no file in a share fails in `open`; otherwise nothing is sent until `connect()`.

- **Connecting** first resolves the host on another thread, because libsmb2's own lookup blocks and cannot be interrupted.
- **Reading** runs libsmb2's asynchronous API on the reading thread, which polls the socket and a pipe for cancelling: no extra thread and no lock. Data is read in blocks of 1 MiB, or the server's maximum if smaller, into 5 buffers allocated in `connect`: the block being read, 3 ahead requested in parallel, and 1 kept behind. Nothing is requested while nothing is read, so pausing does not download the file. Steady reading allocates nothing in Flow's code.
- **Retries**: a broken connection, or 30 seconds without an answer, reconnects and continues from the read position, also while the host is unreachable or refuses the connection (a restarting server, a waking NAS). Delay and count are as for HTTP. `connect` does not retry.
- **Errors** are POSIX errors with the system's wording, e.g. `ENOENT` for a missing file or share and `EAUTH` for a wrong user or password.

### FFmpeg

The demuxer reads through `MediaSource`, with zero-copy packets. It does not call `avformat_find_stream_info`; it reads packets ahead only for what the header lacks. Containers are in [`codecs.md`](../codecs.md#containers).

- **Probing** reads only the first 4 KiB. As in libavformat on partial data, a score of 25 or less counts as unsupported.
- **Trimming**: edit lists and `AV_PKT_DATA_SKIP_SAMPLES` become `Packet.isDiscardable` and `Packet.trim`.
- **Reading ahead** takes at most 256 packets, those of other tracks included; what is still missing is reported as is. It is done for:
    - containers that announce streams with packets (MPEG-TS, FLV); a stream that first appears after opening is not read;
    - VP9, AV1, MPEG-2 without a sequence header, and H.264 and HEVC without a configuration record;
    - audio without a sample rate or channel count (ADTS and LATM AAC in MPEG-TS): the first packet is decoded, so implicit HE-AAC has its SBR rate;
    - private streams without a descriptor in MPEG-TS (type 0x06, as FFmpeg's M2TS muxer writes AAC), whose codec libavformat finds from the contents. What it cannot identify is not a media track, and opening reads up to the limit;
    - H.264 and MPEG-2 in MPEG-TS that may be soft telecine: the durations of 8 frames tell (see [Core protocols](engine.md#core-protocols)). Other containers use their index.

**Video parameters**

- **Configuration record**: H.264 and HEVC `extradata` is always avcC or hvcC. For Annex B `extradata` (AVI, Matroska in VfW mode) or none (MPEG-TS), CoreMedia builds the record from the parameter sets, in MPEG-TS those of the first packet that has them. If that fails it stays empty, and VideoToolbox does not take the track.
- **Annex B** packets of such tracks get 4-byte length prefixes on the Demux thread. Usually this happens in place, without allocating: the missing byte of a 3-byte start code comes from the buffer's padding. In rare cases the packet is copied (extra zeros between units, data before the first start code, or too many 3-byte start codes). Decoders always see contiguous bytes (see [Zero-copy](engine.md#zero-copy)).
- **VP9**: mov passes on only the colors of `vpcC`, and Matroska has none, so Flow builds it from the first keyframe's header. The level is estimated from size and frame rate. Without a keyframe, or for 4:4:0, which `vpcC` cannot express, it stays empty and VideoToolbox does not take the track.
- **AV1**: the first keyframe's sequence header and HDR metadata add to the container's av1C. FFmpeg does not recognize AV1 in MPEG-TS, so that is not supported.
- **Color and HDR** from the container win. The bitstream only fills in what the container leaves unspecified; for VP9, primaries and transfer come only from the container.
- **Chroma format** comes from the record, header, or codec specification; `nil` is what Flow has no type for, e.g. RGB. **Chroma location**, when neither container nor bitstream signals it, is the codec's default, as in libavcodec: left for 4:2:0 H.264, HEVC, MPEG-2, and MPEG-4 Part 2, top left for 4:2:2 and 4:4:4 MPEG-2, center for MPEG-1, unspecified for VP8, VP9, and AV1. So the same stream looks the same in MKV and MPEG-TS. For H.264 Flow reads the SPS itself, because CoreMedia reads top left as center.
- **Matroska** and WebM: pixel aspect ratio, rotation, and HDR metadata come from the container the same way as in MP4. Timestamps are in milliseconds.

**MPEG-TS** (also M2TS) has no index, and its clock starts anywhere, may restart (a new program, a cut, joined files), and wraps at 33 bits. libavformat's search assumes one clock per file, so Flow cuts the file into segments with continuous clocks and searches by file position.

- **Segments**: media time starts at the earliest PTS read ahead. A jump of more than 1 s in an audio or video track opens a new segment that continues where the last one ended, unless other tracks show it to be a gap. All tracks of a segment share one offset, so audio and video stay in sync. Subtitles follow the newest segment.
- **Opening** reads the first 256 KiB, the last 4 MiB, and 15 positions between, then bisects intervals that may hide a jump, probing at most 64 positions. The duration is the end of the last segment. With several programs, only the program of the sampled track defines segments.
- **Seeking** finds the segment, then searches to within 256 KiB. It reads on past the target and starts at the last keyframe before it, going back 1, 2, 4, ... s until there is one.
- A jump that opening missed opens a segment when playback reads it. Later seeks use it, but the duration does not change.

**ADTS** (`.aac` files) has no timestamps without `avformat_find_stream_info`, so Flow counts frame lengths, exactly and without drift.

- The duration is estimated from the first 256 packets and the file size, and exact if they reach the end. For variable bitrates it may be off, and it is not updated.
- Seeking starts at the last frame indexed before the target and reads to the frame that covers it. It lands on the exact frame, but beyond what has been indexed it reads everything in between.
- **AAC in MPEG-TS and HLS**: several ADTS or LATM frames may share one timed PES, so the following frames are timed by their lengths. After a seek, timing starts at the next timed packet.

**HLS**: libavformat's hls demuxer reads the playlist, but variants and segments open through `MediaOpener`, so network I/O stays in `FlowNetwork`. This needs `scripts/ffmpeg-hls.patch` (see [C libraries](packages.md#c-libraries)).

- **Opening**: a remote playlist can open only `http` and `https`; a local one also local files. Byte ranges work. Encrypted streams (AES-128, SAMPLE-AES) are not supported. Each segment is a new request, except byte ranges that follow each other.
- **Variants** are all listed as tracks, and the one with the highest bandwidth plays, as with mpv's `hls-bitrate=max`; the others are not downloaded after opening. WebVTT renditions are not subtitle tracks: libavformat ignores `X-TIMESTAMP-MAP`, so with MPEG-TS, whose clock rarely starts at 0, cues come too early or are dropped.
- **Time** starts at 0 with the first packet, also in live streams.
- **Seeking** goes to the segment that covers the target, then as in MPEG-TS.
- **Live**: a playlist without `#EXT-X-ENDLIST` has no duration and cannot seek (see [State machine and seeking](engine.md#state-machine-and-seeking)); libavformat could, but only in the segments the playlist still lists. It starts at the third segment from the end. EVENT playlists can seek; their duration is that of the segments when opened.
- **Errors**: a segment that does not open is skipped. If opening fails, the error carries the last failure's reason, such as a segment's 404.

**Subtitle preroll**: after a seek, libavformat's Matroska demuxer does not send subtitles that began before the landing cluster and still show. With a subtitle track on, Flow reads from a keyframe at least 1 s earlier, as mpv does, and passes on only those subtitles from before the landing point; audio and video packets are the same as without. Subtitles that began even earlier are missing until the next one. MP4 sends them itself.

**Decoders**

- **Video**: libavcodec in software, decoding directly into IOSurface buffers (see [Decoding](engine.md#decoding)). It picks its output layout from those the runtime accepts and reports no support if none fits.
- **Audio**: libavcodec, resampled with libswresample to the output format. Codecs that carry no speaker positions, such as PCM, use the container's layout for downmixing, or FFmpeg's default for the channel count. Formats are in [`codecs.md`](../codecs.md#audio).
- **Passthrough**: AC-3, E-AC-3, DTS, and TrueHD are packed into IEC 61937 bursts by libavformat's spdif muxer, without decoding, and a seek drops an unfinished burst. AC-3 and DTS use the source's rate in stereo, E-AC-3 four times that, and TrueHD 192 kHz with 8 channels. Tracks must be 32, 44.1, or 48 kHz (TrueHD 48, 96, or 192 kHz); only the core of DTS is sent, so it needs a core rate (see [Passthrough](audio.md#passthrough)).
- **Subtitles**: libavcodec's text decoders output ASS events. The header is the track's own for ASS and made from the default style for tx3g; SRT and WebVTT use libavcodec's. Formats are in [`codecs.md`](../codecs.md#subtitles).
- **Attachments**, such as fonts, are reported by the demuxer with name and MIME type.

The package depends only on the FFmpeg XCFrameworks and the contracts, and no C type leaves it. Another decoder is another module; `FlowEngine` handles choice and fallback.

### Metal

- **Names**: types that use Metal 4 API (`MTL4*`) start with `Metal4`, others with `Metal`. The runtime's id is `metal4`, the presenter's `metal.layer`.
- **Runtime**: `Metal4DisplayRuntime` runs the Display Graph and the Frame Graph and draws [thumbnails](engine.md#thumbnails), with one shared context. It accepts this module's presenters and every `VideoPixelFormat` (see [DisplayRuntime](rendering.md#displayruntime)).
- **Presenters**: `MetalLayerPresenter` shows video in the view that `makeSurface()` returns. `OffscreenPresenter` is only for Benchmarks (see [Benchmark](../benchmark.md#infrastructure)).
- **Nodes**: modules implement `Metal4ShaderNode`, `Metal4SamplerNode`, or, for the Frame Graph, `Metal4FilterNode`. The plugin `MetalLibraryPlugin` compiles a package's `Shaders/` into `<target>.metallib` at build time.
- **Shader ABI**: the headers in `Shaders/Include/Flow/` hold binding indices, function constants, uniforms, the `flow_sample` declaration, and color conversions. Metal and Swift share `ShaderABI.h`, the latter through the C target `FlowShaderABI`. `FLOW_SAMPLER(name)` checks a sampler function's signature at compile time. MSL compiled at run time cannot `#include`, so the headers are also bundled as text, which `Metal4ShaderABI.header()` returns expanded. Breaking changes raise `FLOW_SHADER_ABI_MAJOR`. Third-party modules use the SDK's copy (see [SDK](#sdk)).
- **`FlowFrameInfo`** gives nodes per-frame values: source size, the video's size in the output, texture offset (0, as Flow does not crop), frame count, a random number in [0, 1), and the source's transfer function. It is 48 bytes, laid out alike in MSL and GLSL std140. Fields are only added at the end and `FLOW_TRANSFER_*` values never change, whatever the major, because external modules read it by length.

**Frame Graph segments**: consecutive `Metal4FilterNode`s form one segment (see [Frame Graph](rendering.md#frame-graph)). A node reads the current input frame and, if it declares a `window`, up to 4 frames before and after it. By default it writes one output frame per input frame, at the same time; a node that reads the next frame may raise the frame rate.

- **Groups**: a segment is a chain of `Metal4FrameSegment`s, its groups. A new group starts at every node with a window or a new frame rate, so a window always holds frames in IOSurfaces, and one command buffer encodes a node at most once. Each group pulls the one before, and its pool holds what the next group may hold.
- **Building**: each node prepares for the output of the one before. The segment is skipped if a node does not read that layout, lowers the frame rate, raises it without reading the next frame, changes an unknown one, or has a window above 4. `heldInputFrames` is the sum of the windows, each with its current frame. Without windows the segment holds an input frame only while it processes it.
- **State**: a node belongs to one segment, so it allocates in `prepare` and frees in `deinit`. What it keeps between frames is a cache by `Metal4WindowFrame.index`: the same index is the same frame, consecutive frames have consecutive indices, and a seek or a gap skips one. Nodes need no reset.
- **Zero-copy**: input planes are read directly from their IOSurfaces. Output goes to the group's own pool, which waits when downstream holds all its buffers. Nodes of a group pass private textures between them.
- **Encoding**: one command buffer and compute encoder per output, with a barrier between nodes, on a command queue the segment's groups share.
- **Completion**: `next()` awaits the GPU through commit feedback without blocking a thread. A GPU error throws, and the segment is bypassed. Only one frame per segment is on the GPU at a time, so a node may write its own shared buffers in `encode`.

`FrameTimeline` decides which output comes next and which frames it reads. Nodes never see PTS, seeks, or the end of the file.

- **Output times**: at the same rate, the input's. At a new rate they are evenly spaced from the first frame of the generation, whatever the input's intervals are, until the last input frame ends.
- **Position**: the current frame is the last one at or before the output, and `position`, in [0, 1), is where the output lies between it and the next one, measured on their real times. Within 1 ms of an input frame it is 0, because Matroska rounds PTS to milliseconds. The output keeps its own time.
- **Telecine**: on an input with a `timeGrid`, frames last 3 and 2 fields in turn. For the position, a frame that repeats a field (`VideoFrame.fields`) counts as half a field later than one that does not, which makes them evenly spaced again. Durations do not count: a still lasts any time, and with B-frames MP4 stores those of the decode order. Frames that do not say which fields they repeat, such as VapourSynth's output, stay at their PTS.
- **Edges and gaps**: past the start or end of the stream, a seek, or a gap, a window repeats the nearest frame. An interval above 125 ms and above 3 frames is a gap: nothing is interpolated across it, so a slide show does not morph.
- **Passed frames**: a node with `passesInputFrames`, an interpolator, is not run for an output at an input frame's time or without a next frame. That output is the input frame itself, without a copy, unless the node changes the picture's format, or other nodes of the group still run on it.
- **Landing**: before an exact seek's landing, the last group only times the outputs and draws none, except the one that lasts until the landing.

### Effects

Scalers and sharpening for the Display Graph, written in Metal from published algorithms rather than ported from mpv or libplacebo, and without MetalFX. Both are samplers linked into `flow_display`, so they need no pass of their own (see [DisplayRuntime](rendering.md#displayruntime)). Activation only makes the nodes; pipelines compile in the background when a plan first uses them (see [Compilation](rendering.md#compilation)).

**Scalers** run at the hook `scale` in that hook's light and are chosen with `render.scale` (see [Hook Points](rendering.md#hook-points)); `auto` takes the first of this table. Each output pixel is a weighted, normalized sum of input texels. Downscaling widens the filter to prevent aliasing, up to 32 taps per axis.

| Id | Filter | Radius |
| --- | --- | --- |
| `lanczos` | Lanczos with 3 lobes, separable | 3 |
| `ewa-lanczos` | Jinc with a jinc window, radial (EWA), weights from a table | 3.2383 |
| `spline36` | Spline36 | 3 |
| `catmull-rom` | Cubic, B = 0, C = 0.5 | 2 |
| `mitchell` | Cubic, B = C = 1/3 | 2 |

**Sharpening** runs at the hook `scaled`, with the algorithm of AMD FidelityFX CAS (MIT): an unsharp mask of 5 taps whose strength drops where the 3 x 3 neighborhood already has contrast, so edges do not ring and noise in flat areas is not amplified. Light above SDR white counts as white. The savable Property `render.sharpen` (0-100, CAS sharpness 0-1) sets the strength. At 0 the node is left out, and the plan is the same as without it.

### Libass

`LibassRendererFactory` draws ASS events as overlay images with libass (see [Rendering](subtitles.md#rendering)).

`scripts/build-libass.sh` builds libass, FreeType, and HarfBuzz into one static library and FriBidi (LGPL) as a dynamic framework shipped in the app (see [`THIRD_PARTY_NOTICES.md`](../../THIRD_PARTY_NOTICES.md)). FreeType and HarfBuzz are built with `-Os` and without the features libass does not use; the script lists them. For every system font family, multilingual shaping and rasterization are bit-identical to the full build.

### Dav1d

`Dav1dVideoDecoderFactory` (`dav1d`) decodes AV1 in software where VideoToolbox cannot: other profiles, and chips without AV1 hardware. It decodes directly into IOSurface buffers (see [Decoding](engine.md#decoding)); formats are in [`codecs.md`](../codecs.md#video).

`scripts/build-dav1d.sh` builds dav1d (BSD-2-Clause) as a static library for 8- and 10-bit video, with NEON assembly and `-Os`, which is 82 KB smaller than `-O2` and decodes as fast.

### GLSL

`GLSLCompiler.compile` turns a Vulkan GLSL fragment or compute shader, such as an mpv user shader with its built-in definitions prepended, into MSL 4.0 and its bindings (`MSLShader`): glslang compiles to SPIR-V, and SPIRV-Cross to MSL.

- Sources without `#version` count as `#version 450`. `#include` is always refused, and no file is read.
- Uniforms outside a block share one block, `FlowUniforms`, and resources need no `layout(binding)`. SPIRV-Cross numbers textures, samplers, and buffers from 0 per kind, not in declaration order, and unused resources are left out. Names are the GLSL ones, although SPIRV-Cross renames those that clash with MSL.
- Block members keep their GLSL layout; SPIRV-Cross pads the MSL to match, so a std140 `mat2` becomes a `float2x4`.
- Every call compiles from scratch, on any thread. Callers cache the result and put `GLSLCompiler.translatorVersion` in the key. Errors carry glslang's log or SPIRV-Cross's message.

`scripts/build-glslang.sh` builds both as static libraries with `-Os` and all symbols hidden, because a Homebrew VapourSynth plugin may load another glslang into the process. They add about 3.3 MB to the executable.

### UserShaders

`FlowUserShaders` runs shaders written with the `//!` directives of mpv and libplacebo: `.glsl`, translated to MSL by `FlowGLSL`, and `.metal`, written in MSL against Flow's Shader ABI. Both share the parser, hook semantics, and node, and can be mixed in `render.display-nodes`.

- **Import**: files are copied to the module's storage (see [Locations](../settings.md#locations)) under their own name, replacing one of the same name. A file that does not parse is refused with the reason. Importing, listing, and removing happen only on the Processing page (see [Module UI](#module-ui)); MCP, the CLI, and `flow://` cannot import a path. Files changed or added in Finder are read again when that page lists them.
- **Node type**: each file is a Display node type `user-shader.<file name>` whose parameters are its `//!PARAM`s, an `ENUM` being a choice by name. Users add it to `render.display-nodes`, like mpv's `glsl-shaders`; one shader can be used several times, each entry with its own parameters and storage. A file that cannot run still registers its type, without parameters, so the statistics say why.
- **Nodes**: each pass becomes a node at each of its `//!HOOK`s, with a pass of its own, named `<name>#<pass>@<HOOK>`. At one hook, registered nodes run before those of `render.display-nodes`.

| mpv name | Hook |
| --- | --- |
| `LUMA`, `CHROMA`, `ALPHA`, `RGB`, `XYZ` | `plane` |
| `CHROMA_SCALED`, `ALPHA_SCALED` | `plane-scaled` |
| `NATIVE`, `MAIN` (also `MAINPRESUB`), `LINEAR`, `SIGMOID`, `PREKERNEL`, `POSTKERNEL`, `SCALED`, `OUTPUT` | The hook of that name |
| Any other | None; the pass is left out and logged |

- **Bindings**: `HOOKED` and the hooked stage's own name are the input, others come from the [Texture table](rendering.md#texture-table). A pass that binds neither does not read the input. `//!SAVE` of the hooked stage replaces the picture.
- **Making an entry** compiles all its passes in the background, and the picture stays as it is until then. If one pass fails, the whole entry is skipped, with the reason in the statistics and on the Processing page. Changing a normal or `DYNAMIC` parameter keeps the nodes; changing a `CONSTANT` or `DEFINE` makes them again and keeps the old ones until they are ready.
- **Hooks that never fire**, such as `LINEAR` while scaling light is gamma or `RGB` for a Y'CbCr source, skip their nodes. If no other pass of the shader changes the picture, the statistics OSD and the Processing page say why.
- **Too slow**: if the passes together keep taking longer than a frame is shown, all nodes of that entry are bypassed. Flow tries again by itself later, and at once when parameters or nodes change (see [Compilation](rendering.md#compilation)).

**What is evaluated**

- `//!WHEN`, `//!WIDTH`, and `//!HEIGHT` can read the size of any texture, bound or not, as in libplacebo. `OUTPUT` is the scaled size, and `NATIVE_CROPPED` is `NATIVE`, as Flow does not crop. A pass is skipped if a name does not exist or `//!WHEN` is 0.
- Output is `rgba16Float`. `//!OFFSET` moves the picture by output pixels; with `ALIGN`, the output lines up with the source.
- Sampling is linear and clamped to the edge, at LOD 0. A pass without `//!COMPUTE` runs one thread per output pixel.
- Frame info, coordinate shifts, multipliers, and normal and `DYNAMIC` parameters must fit in 256 bytes per pass, or the shader is skipped.
- `linearize` and `delinearize` use the source's transfer function at every hook, as in libplacebo. For SDR that is a 2.4 power with zero black, while libplacebo's BT.1886 has the black level of a 1000:1 contrast.

**Resources**

- **`//!TEXTURE`** (1D, 2D, 3D) is made once per entry and shared by its passes. `16f` data is stored as 32-bit floats in the file, as in libplacebo, and kept in half precision; 3 components get an alpha of 1.
- **`//!STORAGE`** textures and buffers keep their contents across passes and frames, also through seeks and new files, and are cleared when the entry is made again. Without data they start as 0. A storage texture cannot have 3 components, and one that a pass both reads and writes needs a format the GPU can read and write; otherwise the shader is skipped. Passes that use storage add their own barrier, since the runtime orders passes only by the plan's textures.
- **`//!BUFFER`** is a std140 uniform block, or std430 with `//!STORAGE`, whose `//!VAR`s are used by name. Its data must be empty or exactly as long as the layout.

**`.metal`**

- It must declare `//!FLOW <major>` with the current `FLOW_SHADER_ABI_MAJOR` or the one before.
- The names of the GLSL version are available, such as `HOOKED_tex`, `frame`, `vec4`, and the parameters. The body becomes part of a struct, so it cannot declare threadgroup memory or program-scope constants. `//!COMPUTE` passes write `out_image` and can read the thread positions.
- `//!BUFFER` is not supported; a shader with one is skipped. Storage textures are read and written with `NAME.read` and `NAME.write` and always need a format that can do both.

**Cache**: `~/Library/Caches/dev.lanstar.flow/UserShaders/` holds the MSL translated from GLSL and an `MTL4Archive` per shader. Keys include the source, the translator's version, and the Shader ABI. It can be deleted at any time; an archive that no longer fits after a system update is written again.

**Comparison with mpv**: `UserShaderGoldenTests` draws the shaders in `Packages/Composition/Tests/FlowCompositionTests/ShaderGoldens/` with the shipping player and compares them with mpv gpu-next's screenshots, at 40 dB PSNR or more (34 dB where `linearize` in scaling light differs by the black level above). After changing a shader or `cases.json`, run `scripts/make-shader-goldens.py` (needs mpv and ffmpeg). `--popular DIR` does the same for well-known shaders such as FSRCNNX, RAVU, and Anime4K, compared when `FLOW_POPULAR_SHADERS=DIR` is set.

### VapourSynth

Runs imported `.vpy` scripts as Frame Graph nodes, with the VapourSynth the user installed with Homebrew.

- **Installation**: the cask installs it with `depends_on formula: "vapoursynth"`, which brings Python and zimg; DMG users run `brew install vapoursynth` (see [`installation.md`](../installation.md)). It is not put into the app, where it would break the signature and be replaced by updates.
- **Finding it**: if the savable Property `vapoursynth.path` is set, only that `libvsscript.dylib` is tried. Otherwise Flow looks in Homebrew, first in the formula's own venv, then in the `site-packages` of its Pythons (`pip install`), the newest Python first. It uses the Python that owns that `site-packages`. If `~/.config/vapoursynth/vapoursynth.toml` (or `$XDG_CONFIG_HOME/vapoursynth/`) does not list the library with a valid Python, Flow runs that Python with `-m vapoursynth config`. Left to itself, VSScript would use the app's `PATH`, which lacks Homebrew.
- **Activation** registers only the Property and the settings page (PERF-02). The search runs in the background and registers the runtime and node type when it succeeds; otherwise the page shows why. A new `vapoursynth.path` starts another search. What is registered stays registered, and if VapourSynth is then not found, segments fail with the reason.
- **Loading**: the first segment, or listing plugins, loads VSScript and starts Python: about 35 ms warm and 12 MB on an M4 Max. Without a script nothing is paid. Python cannot be unloaded, so a process loads one VapourSynth for good, and another path needs a restart, which the page says. Flow sets no environment variables; `PYTHONHOME` and `PYTHONPATH` inherited from a terminal still apply.
- **In process**: VapourSynth, Python, plugins, and scripts run inside Flow, without a helper or IPC ([ADR 28](../architecture.md#decisions)). A crash there ends Flow. The app lacks `com.apple.security.cs.allow-jit`, which plugins that use a JIT need.
- **Process-wide state** (R82 from Homebrew): starting Python sets only `LC_CTYPE`, from the environment, on which nothing in Flow depends. It installs no signal handlers. Flow ignores SIGPIPE before loading, as mpv does, because plugins write to sockets without `SO_NOSIGPIPE`, e.g. SVP's after SVP Manager has quit. VapourSynth runs one thread per core at default QoS, below Flow's decoding threads. Its frame cache is limited to 1 GiB instead of a quarter of memory.

**Scripts**

- `vapoursynth.script` ("VapourSynth Script") has one parameter, `script`, the name of an imported file. Import a script on the Processing page or the module's page; it goes to the module's storage, replacing one of the same name.
- A script reads its input from `video_in` and calls `set_output()`. It also gets mpv's `container_fps` (0 for a variable frame rate), so scripts written for mpv work unchanged.
- The source is read when the node is made. A video that is playing keeps the old version of an edited or replaced script until the node list changes or another video opens.

**Runtime**: `VSRuntime` runs any node that conforms to the public `VapourSynthFilterNode`, so other modules can offer their own. VapourSynth's core and C types stay private.

- **Graph**: consecutive nodes form one VapourSynth graph; each script's `video_in` is output 0 of the one before.
- **Seeking** throws the graph away and evaluates the scripts again, about 2 ms to rebuild the core. The graph evaluated on load serves the first generation. An evaluation cannot be stopped, but a cancelled `next()` returns at once, evaluations still queued are skipped, and so quick seeks do not pile up. A graph with another output format than before is an error.
- **Frame numbers**: VapourSynth has random access, while the Frame Graph streams. Frame `n` is the nth input frame of the generation; the source filter waits until it has been pulled, and 4 outputs are requested ahead. The clip reports 2^24 frames, so filters that allocate by length, like VDecimate, may need much memory.
- **Input window**: recent input frames are kept for filters that look back, each a copy (about 25 MB at 4K 10-bit). The window starts at 4 frames, grows with what the script asks for up to 16, and never shrinks. With a changed frame rate it is always 16. Asking for a frame that has left the window is an error, so a script that first goes back more than 4 frames may be bypassed.
- **Time**: at the input's frame rate, output `n` takes the time of input `n`. At another rate, times count from the generation's first frame, and output stops where the input ends. A script whose output has a variable rate (0) cannot run.
- **Formats**: input is 8- or 10-bit Y'CbCr, 4:2:0, 4:2:2, or 4:4:4, planar or bi-planar. Output is planar Y'CbCr with 8 or 10 bits, or full-range RGB with 8, 10, or 12 bits. Anything else is converted with `resize` at the end: RGB above 10 bits and floating point to 12-bit RGB; Y'CbCr above 8 bits to 10; gray to 4:2:0.
- **Copies**: VapourSynth cannot import external memory, so pixels are copied once on the way in and once on the way out. Keep VapourSynth nodes next to each other.

**Cost** (M4 Max, release build, `VapourSynthMeasurementTests`)

| What | Cost |
| --- | --- |
| A script that returns `video_in` | About 1 ms per frame at 1080p 8-bit, 1-5 ms at 4K 10-bit |
| Keyframe seek | As without nodes, about 17 ms |
| Exact seek at 1080p with `BoxBlur` | Median 310 ms instead of about 100 ms: every frame from the keyframe on goes through the script |
| Memory, `video_in` returned | About +45 MB at 1080p, +270 MB at 4K 10-bit |
| Memory, `AverageFrames` over 2 frames each side | About +940 MB at 4K 10-bit, mostly VapourSynth's frame cache |

Part of that memory stays in the process after playback stops, but does not grow when it starts again.

**Errors**: Python exceptions (with their traceback), a missing `set_output()`, unsupported input or output, and a variable frame rate are shown in the statistics OSD and on the Processing page, at that node. A failed or too slow evaluation skips the entry; a frame that fails or takes too long bypasses the segment (see [Frame Graph](rendering.md#frame-graph)). Neither is tried again until the list changes or another file opens.

**Settings page**

- It shows the version, Python, and library found, or why there is none with the command to install it.
- Scripts can be imported, edited in a text editor, and removed.
- List Plugins loads VapourSynth, which then stays, and lists the plugins with their versions and files. The page names the folder they load from, `plugins` beside the library; VapourSynth also reads `VAPOURSYNTH_EXTRA_PLUGIN_PATH`. Flow does not install or remove plugins.

### SVP

`FlowSVP` lets SVP Manager control frame interpolation through mpv's JSON IPC. SVP reads the video's properties, then adds the VapourSynth script it wrote with `vf add @svp:vapoursynth=<script>:4:25`. Flow serves the same socket, and SVP takes it for mpv. Profiles, rates, and switches are in SVP Manager; Flow has no settings for them.

- **Activation** checks once whether `~/Library/Application Support/SVP4/` exists and the process is an app; otherwise it registers nothing. Tests and benchmarks therefore open no socket: they would take SVP from the player in use, and SVP Manager 4.7.2 crashes if they end during its handshake. If SVP is installed later, restart Flow. The socket and the node type exist only while `vapoursynth.script` does. The module can be turned off on the Modules page.
- **Socket**: SVP Manager polls only fixed paths, `/tmp/mpvsocket` and `/tmp/iinasocket` by default. Flow takes the first that no program listens on, replaces files a crash left behind, and opens none if both are in use, which the settings page says. The file's mode is 0600, only connections of the same user are accepted, and Flow deletes only a file it made.
- **Protocol**: only what SVP uses. That is reading the video's mpv properties, `pause`, observing `path` and `display-names`, `vf`, and the events `seek` and `playback-restart`. `mpv-version` answers `mpv v0.41.0`, since SVP needs 0.38 or later. `estimated-vf-fps` is the output rate of the Frame Graph.
- **Filter**: `vf add` accepts one `vapoursynth` filter whose script is directly in SVP's `scripts/` folder. It becomes the last entry of `render.frame-nodes`, of type `vapoursynth.svp`. Like mpv's `vf`, it is a run-time change and not saved to `settings.json`; if a change of that file replaces the list, the entry is put back. It is removed when SVP removes it, or 5 seconds after SVP's last connection closed, so its script does not run on later videos.
- **Node type**: the Processing page does not offer `vapoursynth.svp`, because the socket replaces every entry of it. Only scripts SVP added in this launch are accepted, so `settings.json`, MCP, and the CLI cannot name another. It runs on `VSRuntime`, and the script loads SVP's plugins from the SVP app.
- **Errors**: `vf add` with a file that is missing or outside `scripts/` answers `error running command`. Skipped and bypassed segments are reported like any other node's.
- **Cost**: one socket and one background queue, only with SVP and VapourSynth installed. Flow does not poll. The module is about 83 KB (release, arm64).
