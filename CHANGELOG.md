# Changelog

## [Unreleased]

### Added

### Improvement

### Fixed

## [0.3.0] - 2027-01-03

### Added

- Install a module from the website: the Install button of [Community Modules](https://flow.lanstar.dev/modules) opens Flow, which downloads the module and asks you to confirm. It is a `flow://install?id=…` link, which only takes modules on the list (see `docs/cli.md`)
- Module SDK 0.4.0 (Swift) and 0.2.0 (Rust): a module's Frame Graph nodes can read up to 4 frames before and after the current one and raise the frame rate, for frame interpolation and temporal filters (capability `frame.node.window`, see [Module development](docs/module-sdk.md#node-types)). `TestFilterNode.makeSegment` runs such a node on the GPU in tests. Modules built with earlier SDKs keep working

### Improvement

- Settings window, Modules page: installed modules and Community Modules are one list. The top of the page has a search field, filters (Installed, Not Installed, Hide Built-in Modules, which is on by default), and ways to add a module (Choose File…, Install from GitHub…). The link to the GitHub repository is next to the version, and the license is no longer listed
- The website is in English and Traditional Chinese and picks one by the browser's languages; a link in the header switches
- `flow-module build` packs all resources of a SwiftPM module's targets, such as a file of weights, not only its metallib
- `flow-module test` runs Frame Graph nodes on four frames of 64x64 instead of one of 4x4, so a node that interpolates between frames is checked too
- The documentation, including the docs on the website, is in English, shorter, and checked against the code

### Fixed

- A gap in a video's timestamps no longer turns off a Frame Graph node that changes the frame rate, such as SVP
- `flow-module test` no longer crashes in `frame-encode` for modules with Frame Graph nodes
- With frame interpolation to 60 fps or more, drawing no longer makes new textures for almost every frame, which cost CPU time on the render thread
- Subtitles in Burmese, Khmer, Balinese, and Indic scripts no longer show some letters in the wrong form or place, for example in long Burmese lines
- HLS playlists with several variants and an `EXT-X-START` tag did not open. They now play
- Seeking near the end of an HLS stream that is still growing (an `EVENT` playlist) no longer fails
- The website's page for a missing address follows the dark theme and has a title
- When the last packet of an AV1 video was damaged, software decoding also lost the few frames before it

## [0.2.0] - 2026-12-29

### Added

- The interface is available in Simplified Chinese, Japanese, Korean, German, French, and Spanish, following the system's preferred languages
- When the video's frame rate fits the display's refresh rate, playback follows the display, so a frame no longer repeats every few seconds to tens of seconds. Examples: 23.976p, or SVP output at 119.88 fps, on a 120 Hz display; 23.976p with 3:2 on 60 Hz. The audio speed changes by at most 1%. Set `video.sync` to `audio` to follow the audio instead
- The statistics OSD and MCP `statistics` show the sync mode, vsyncs per frame, and speed correction. The Video page of the Settings window switches the sync mode
- Welcome window: with no video open, it shows `Open…` and recently played files. Click the latest file or press Return to resume it; the others are grouped by date with the time left. Remove single files or clear them all. It does not appear when Flow is launched by opening a file from Finder or `flow`
- Dragging a file over the player window shows that dropping it plays it
- Right-click the video to play or pause (not on the control bar or the adjustments panel)
- Open AAC audio files in ADTS format (`.aac`), with a duration and a working seek bar. The duration is estimated from the bit rate at the start, so it can be slightly off for VBR files
- Play RGB video in H.264 (High 4:4:4 Predictive), HEVC, VP9 (Profile 1 and 3), and AV1, 8-bit and 10-bit, with software decoding. HEVC uses hardware decoding on chips with a 4:4:4 hardware decoder
- Play 12-bit HEVC, VP9, and AV1 with software decoding. 10-bit monochrome HEVC and AV1 fall back to software decoding when no hardware decoder supports them
- Play AAC audio in LATM in MPEG-TS (stream type 0x11, used by some DVB and ISDB-Tb broadcasts). Such files had picture only
- `set <property> <value>` Command, as in mpv: sets a Property from text in `input.conf`, `flow -c`, and MCP `command`, for example `set sub.track no` to turn subtitles off. Command arguments can be quoted, so they can contain spaces or start with `#` (see `docs/architecture/player-api.md#key-bindings`)
- Play video and audio from `http` and `https` URLs with `flow <url>`, a `flow://open` link, or MCP `load`, with seeking. Flow reconnects after a dropped connection, and waits in place for data on a slow network instead of ending. If a URL cannot be opened, the message gives the server's response or the connection error, such as server not found or HTTP 404
- Play HLS streams (`.m3u8`) from `http` and `https` URLs or a local playlist, with MPEG-TS or fMP4 segments. Flow plays the variant with the highest bandwidth and supports seeking. Live streams have no duration, cannot seek, and finish when the stream ends. If a segment cannot be opened, the message gives the server's response. Encrypted HLS is not supported, and WebVTT subtitles in HLS are not shown
- Play video and audio from SMB (`smb://`) URLs without connecting in Finder first. The URL can contain a user and password (`smb://user:pass@nas.local/share/video.mkv`); without them Flow signs in as a guest. Seeking works, and Flow reconnects when the connection drops or the server stops responding. A wrong user or password and a missing file or share are reported as such
- Play video and audio from WebDAV (`dav://`, `davs://`) URLs, with the same behavior as `http` and `https`. All four can contain a user and password (`davs://user:pass@nas.local/movies/video.mkv`). A wrong user or password shows the server's response (HTTP 401)
- `File › Open URL…` (⇧⌘O) and an `Open URL…` button in the welcome window play a URL you enter. You can also drag a video link from a web page to the window
- Audio passthrough (experimental, not verified on a receiver): set `audio.passthrough` to `true` in `settings.json` to send AC-3, E-AC-3, DTS, and TrueHD undecoded to a receiver or TV, if the system output device (such as HDMI) supports it. Flow takes exclusive use of the device and restores it on pause and at the end
- The VapourSynth page of the Settings window edits imported scripts (⌘S saves). A playing video picks up the change when the node list changes or another video opens
- The VapourSynth page of the Settings window lists the plugins VapourSynth loads, with name, version, and file. VapourSynth loads only when you press List Plugins
- User shaders support `//!BUFFER` (uniform blocks, and storage blocks with `//!STORAGE`) and `//!TEXTURE` with `//!STORAGE`, with output matching mpv. Storage keeps its content across passes and frames, such as per-frame statistics, until the shader is added again or a `CONSTANT` or `DEFINE` parameter changes. `.metal` shaders can also use `//!TEXTURE`; a `.metal` shader with `//!BUFFER` is not supported and is skipped
- Community Modules: the Modules page of the Settings window lists reviewed community modules and installs them after you confirm. Each module is pinned to one version and is not installed if its SHA-256 differs from the list. Check for Updates updates modules installed from here according to the list. The website shows the same list at [Community Modules](https://flow.lanstar.dev/modules). Module authors join with a PR to `community/modules.json`, checked with `flow-module catalog lint`
- Install, update, and uninstall third-party modules on the Modules page of the Settings window: choose or drop a `.flowmodule`, or enter a GitHub URL (a repository, a release, or a module's folder). Before installing, Flow shows the version, source, and required capabilities, and warns that modules run with Flow's permissions. Opening a `.flowmodule` in Finder or running `flow-module install` shows the same confirmation
- Third-party modules can register Display Graph nodes through `flow_module.h` or the Swift `FlowModuleSDK` (module SDK 0.3.0)
  - Nodes run on Flow's Metal 4 runtime from a metallib in the bundle's `Contents/Resources/`, and can read Properties
  - A node can have several dispatches. Flow allocates the intermediate textures between them at the picture size, and they share memory with textures used at other times
  - Output and intermediate textures can have one, two, or four channels (`TextureFormat`). A node on the luma plane that outputs `r16Float` uses 17 MB at 4K instead of 66 MB
  - `configure` reads the size of `NATIVE` from `context.nativeSize`, which avoids binding `NATIVE` and the extra pass that merges its planes
  - The SDK includes Flow's shader headers and the `FlowMetalLibrary` plugin, which compiles a target's `Shaders/` into a metallib. `flow-module build` puts the metallib in the `.flowmodule`, and `verify` checks it
  - `FlowModuleSDKTesting` runs node tests on the GPU with a chosen output texture, uniforms, and input bit depth or format, measures GPU time per frame with `gpuTimes`, and checks that a node's per-frame `encode` does not allocate
- When a third-party module crashes Flow, the next launch says so. A module that crashed while loading is turned off; for one that crashed while running, you choose whether to turn it off. After repeated crashes soon after launch, Flow offers to restart in safe mode (or hold ⇧ while launching)
- `flow-module --version` lists the ABI, the Swift and Rust SDK versions that `init` uses, and the supported capabilities. When `verify` reports a missing capability, it also lists the supported ones and suggests the right name for a near miss (`media.sources` → `media.source`)
- `flow-module test` checks any module with Flow's own loader
  - Loading and activation: Flow accepts every registration (capability, id prefix, duplicates), activating again after deactivation registers the same components, `FlowModule.destroy` runs after `retire` with no `FlowRef` left, and `requires` holds
  - Nodes and samplers: `prepare` succeeds, including nodes for every option of a node type and those skipped because `configure` fails, and the output size and format do not make Flow skip the node
  - One frame of each node through Flow's adapter: no Metal validation errors, the output is fully written, and `encode` does not allocate (apart from Metal's allocation at an encoder's first barrier)
  - Checks run in parallel, each in its own process, so a crash or hang fails only that check. If `activate` fails, the checks that need it are skipped
  - `--spec` is for authors of SDKs in other languages. It checks a module that implements `SDK/conformance/SPEC.md`: registering and calling each component, `REVOKED`, `INCOMPATIBLE`, id prefixes, and the nodes' GPU passes
  - It runs `flow-module-conformance`, which has the scenarios built in and is installed with `flow-module`
- `flow-module init --lang swift|c|rust|cpp` creates a Swift, C, Rust (Cargo), or C++ (CMake) module project and prints the next steps (build, unit tests, `flow-module test`)
  - `--sdk <Flow checkout>` uses the SDK of a checkout
  - The C template tests with Swift's `TestHost()` and has `FlowMetalLibrary` set up. The C++ template's tests include a complete fake Flow that records registrations and times out after 30 seconds. CMake projects link the SDK's `FlowModule::ABI`
  - `--c` is now an alias of `--lang c` and will be removed in the next version
  - `flow-module build` picks the build tool from `Package.swift`, `Cargo.toml`, or `CMakeLists.txt`. In Cargo and CMake projects it compiles `Shaders/*.metal` in the project root with Flow's shader headers into a metallib in the `.flowmodule`
- Swift module SDK: less code to write
  - `uses` defaults to all capabilities, `host.componentID(_:)` builds component ids, and `host.makeShaderLibrary(device:)` loads the bundle's metallib
  - `Metal4ComputeKernel` replaces a node's own pipeline cache and dispatches by texture size or a given thread count. `pass.storeUniform(_:at:)` checks the range
  - In `FlowModuleSDKTesting`, `TestHost(MyModule.self)` takes the module id from `flowmodule.json`, finds components by name, and opens URLs by scheme with `open`. `render(TestImage)` runs a node in one step and checks that the output is fully written
  - The template has `FlowMetalLibrary` set up
- Rust module SDK: crate `flow-module-sdk` 0.1.0, with the raw bindings in `flow-module-sdk-sys`
  - Traits for media sources, demuxers, video, audio, and subtitle decoders, and Display Graph nodes; `flow_module!` exports the entry point
  - Metal objects are `objc2-metal` types. The crate re-exports the `objc2-metal` and `objc2-foundation` that nodes need
  - A panic in a callback fails that call and does not cross the boundary
  - Safe to use without `unsafe`: the source, opener, and `FrameSink` that Flow passes to demuxers and decoders fail (`REVOKED`) or do nothing once released, and `PcmSink` is only lent to `decode` and `drain`
  - `flow-module init --lang rust` projects use it
- `flow-module verify`, `test`, and `install` without a file use the `.flowmodule` that `build` packaged in the project, and `build` deletes other versions of the same module. Errors print only the usage of that command, and `flow-module help <command>` prints its options. `build` checks the manifest's `abi` and `requires` first, and a Cargo project's version must match the manifest
- Rust module SDK: the same conveniences as Swift
  - `USES` defaults to all capabilities; `host.component_id`, `host.make_shader_library`, `Metal4ComputeKernel`, and `pass.store_uniform` work as in the Swift SDK
  - With the `testing` feature, `TestHost::new::<MyModule>()` takes the module id from `flowmodule.json`, checks registrations as Flow does, and drives each component. The template's tests are in `tests/` and use it
  - `Metal4NodeObject` keeps a node's own residency set, buffers, and textures without `unsafe`
  - `NodeContext::new` lets tests call `configure`, and the re-exported `objc2-metal` enables the features that barriers need
- Display Graph nodes of third-party modules can return state for the current picture setup from `configure` (`NodeTextures.state`, capability `display.node.state`; in C, `FlowNodeTextures.state` and `state_release`) and read it in `encode` from `pass.state`. An old setup keeps reading its own values until the GPU is done, so nodes need no atomics. A Property change redraws with the new state
- Third-party modules can register their own Properties, such as a node's switch or strength (capability `vocabulary.property`; `PropertyDescriptor` in the Swift and Rust SDKs, JSON to `register_property` in C)
  - Types are bool, int, double (with an optional range), string, and choice. Names start with the module id
  - They can be saved in `settings.json`, set from MCP and `input.conf`, and read by nodes through `properties`. They are removed when the module is turned off
  - `FlowModuleSDKTesting` and Rust's `TestHost` check them as Flow does and list them
- Third-party modules can register node types (capability `node.type`; `NodeType` in the Swift and Rust SDKs, `register_node_type` and `FlowNodeType` in C)
  - Each item of `render.display-nodes` has its own parameters (number, bool, or choice). The module's `make` creates the node from them in the background, and `update` can keep the node when they change
  - `FlowModuleSDKTesting` and Rust's `TestHost` check parameters as Flow does and call `make` on another thread. `flow-module test` covers creating, keeping, and drawing
- Third-party modules can register samplers (capability `display.sampler.metal4`; `Metal4SamplerNode` in the Swift and Rust SDKs, `isSampler` in the descriptor and `FlowMetal4Sampler` in C)
  - The module provides only a `[[visible]]` function in its metallib, optionally specialized with function constants. Flow links it into its own pass: as a scaler at `scale`, or sampling per pixel at other hooks. The following steps finish in the same pass, with no extra texture written and read back
  - Node type items can also provide samplers
  - `FlowModuleSDKTesting` links the function into a test kernel and runs it on the GPU, and the drawing and `encode` scenarios of `flow-module test` cover samplers
- Third-party modules can register Frame Graph (preprocessing) node types (capabilities `frame.node` and `frame.node.metal4`; a `NodeType` whose `graph` is `.frame` with `Metal4FilterNode` in Swift, `NodeGraph::Frame` and `EntryNode::filter` in Rust, `FLOW_NODE_GRAPH_FRAME` and `FlowNodeSink.add_frame_node` in C)
  - Items of `render.frame-nodes` process each frame with the module's Metal 4 node, in the same segment as Flow's built-in nodes. They read and write IOSurfaces with zero copy, and Flow commits and waits for the GPU
  - `TestFilterNode` in `FlowModuleSDKTesting` runs one frame on the GPU, and `flow-module test` runs Frame Graph nodes in Flow's segment
- Postprocessing list on the Processing page of the Settings window: add nodes from modules (such as Anime4K and ArtCNN) without editing `settings.json`, change their parameters, turn them on or off, drag to reorder, and remove them. User shaders are in the same list, and the same kind can be added more than once. While playing, it shows the GPU time per frame and why a node has no effect. This list replaces the User Shaders section: imported files expand below it, where you can add them again or delete them. Removing a shader from the list no longer deletes its file

### Improvement

- Swift modules from `flow-module init` rename the SDK by module id with `moduleAliases`. Loading several Swift modules no longer logs "Class … is implemented in both", and activating 10 modules takes 7 ms instead of about 17 ms. `flow-module build` warns about a Swift module without the rename and prints the setting to add
- `flow-module` no longer waits about 65 ms extra after each call to a tool such as `ditto`, `codesign`, `swift`, or `cargo`: `verify` is about 4 times faster, `pack` about 3 times, and `build` of an unchanged Cargo project about 2.5 times. `checksum` uses about one twentieth of the memory on large files
- `flow-module build` puts the project root's `LICENSE` (or `LICENSE.txt`, `LICENSE.md`) in the `.flowmodule`, so every copy carries the license. `verify` warns when a module has none; Community Modules require it
- `flow-module build` strips local symbols from the module's dylib, which makes Swift modules about half the size. The symbols stay in `.build/flow-module/<id>-<version>.dSYM` for reading crash reports (see `docs/module-sdk.md#build-and-package`)
- `FLOW_STR` in `flow_module.h` is an expression that can be passed as an argument. C no longer needs the `(FlowStr)` cast, which did not compile. The header's comments now use C terms and start with a registration example
- The subtitle capability of modules is now named `subtitle.decoder` (`FLOW_CAP_SUBTITLE_DECODER`, Swift `.subtitleDecoder`, Rust `Capability::SUBTITLE_DECODER`). When Flow rejects a registration, it says how to fix it: whether Flow or the module's `uses` lacks the capability, which prefix the id needs, or that the vtable's `size` is not set. Error codes appear by name, such as `(incompatible)`
- `modules.list` in MCP `status` includes the version (`version`), source (`source`), and preference order (`placement`) of third-party modules
- Installing a module from GitHub shows the download progress (downloaded and total size), or only the downloaded size if the server does not give the total
- Component and node ids of third-party modules must start with the module id and `.` (such as `com.example.hello.source`), or registration fails. This prevents name clashes between modules. Modules get their own id from `FlowHost.module_id` (`ModuleHost.moduleID` in the SDK), and `TestHost` in `FlowModuleSDKTesting` checks the same rule
- User shaders are now items of `render.display-nodes` (`{"type": "user-shader.<file name>", "bypass": false, …parameters}`)
  - Each shader has its own parameters. Parameters with the same name are no longer shared, and a shader can be added more than once with different parameters
  - `entry` in the statistics and MCP `statistics` is the position in `render.display-nodes`. The nodes' `userShader` field is removed; use `type` instead
  - At launch, `render.user-shaders` and `render.user-shader-opts` in `settings.json` are rewritten to `render.display-nodes`. Both Properties are removed, and writing them through MCP fails
- `bindings` of a third-party module's node first look for a texture saved with `savedTexture` by the same module, then by other nodes. Names no longer need the module id prefix
- ProRes uses VideoToolbox's native 16-bit output, which saves a conversion. ProRes 4444 keeps 12 bits instead of being reduced to 10
- Chips with an AV1 hardware decoder (M3 and later) decode AV1 (Main) in hardware, with about a third of the CPU use of software decoding at 1080p. If hardware decoding fails, playback continues with software decoding. These chips also play 10-bit monochrome AV1
- The MCP `command` tool's description lists the usage and purpose of each Command. When you edit a shortcut in the Settings window, wrong arguments show the Command's usage
- The first frame after opening or seeking appears sooner: until playback starts, Flow draws at the display's highest refresh rate, about 10 ms faster on ProMotion displays
- The first frame of the first file opened after launch appears about 15 ms sooner
- Videos on servers without range requests cannot seek: the seek bar, seek shortcuts, and system skip controls are disabled, and `seek` returns `notSeekable` without interrupting playback. Before, every seek downloaded from the start. The read-only `playback.seekable` Property tells whether seeking works
- Frame Graph nodes (such as SVP interpolation and VapourSynth scripts) process about 0.5 seconds ahead instead of 5 frames (at 4K, at most about 10 frames, 256 MiB). This absorbs uneven processing times and drops fewer frames
- The Settings window's sidebar uses monochrome symbols instead of a colored tile for each page. Pages are grouped under the headings Player, Media, Control, and Extensions
- RGB output from VapourSynth scripts is shown directly as G, B, and R planes (8, 10, and 12-bit) without conversion to Y'CbCr. Floating-point RGB is converted to 12-bit
- SVP is a separate module, so you can turn it off on the Modules page of the Settings window and keep VapourSynth scripts. The SVP Manager socket is on its own SVP page
- `render.node-types` read through MCP gives the module of each node type (`module`)
- Node rows on the Processing page of the Settings window have a checkbox that turns the node on, instead of a "Bypass" checkbox; the saved `bypass` value is the same. The "+" menu is grouped by module. If no module provides a listed type any more, the row says why and can still be removed
- The statistics OSD no longer lists Display nodes turned off with `bypass`, or steps that a working node skips (such as those the scaling factor does not need)
- Nodes in MCP `statistics` have `savesTexture` when they only save a texture for other nodes. Display items turned off with `bypass` always have the `skippedReason` `bypassed`
- Postprocessing nodes bypassed for being too slow are tried again automatically, so a GPU slowed for a while by heat or load no longer needs a settings change or reopening the file. The first retry comes after 30 seconds of playback, and the wait doubles after each failure up to 8 minutes. Changing the node's settings or the video retries at once. The row, statistics OSD, and MCP `statistics` mark the reason as temporary
- When a node is expanded on the Processing page of the Settings window, its parameters align with the node's name

### Fixed

- When `settings.json` or `input.conf` was not valid UTF-8 (such as comments saved as Latin-1), changing a setting in the Settings window permanently replaced those characters with `�`. Flow now shows a message, leaves the file unchanged, and applies it once it is saved as UTF-8
- Some MP4 files now use the nominal frame rate (such as 24000/1001) instead of the timestamp average (such as 1532115000/63901963), which made SVP interpolation fail (`SVSmoothFps: 'scene.mode' value isn't supported`) or be skipped for an out-of-range output frame rate
- H.264 and MPEG-2 video with soft telecine (3:2 pulldown flags that play 23.976p as 29.97 fps) in MP4, MOV, and MPEG-TS shows every frame in 3:2 on 60 Hz and 120 Hz displays. Before, 120 Hz displays refreshed at 24 Hz, and MPEG-TS was detected as about 19.98 fps and refreshed at 20 Hz, so some frames missed a refresh
- The Audio page of the Settings window no longer shows audio passthrough: turning it on had no effect in v0.1.0, and passthrough is not verified on a receiver. `audio.passthrough` can still be set in `settings.json`
- RGB HEVC (4:4:4, identity matrix) had wrong colors on chips with an HEVC 4:4:4 hardware decoder (such as M4 Max), because it was treated as Y'CbCr and converted with BT.709. It is now shown directly as G, B, and R
- In MPEG-TS files with several AAC frames per PES (such as output of recent FFmpeg), audio frames after the first in a PES had no time. They are now timed by frame length
- MPEG-1 video without a chroma location is centered, as the specification says, instead of left-aligned. Color edges are no longer off by half a chroma sample
- H.264 video marked with a top left chroma location is shown that way instead of centered. Color edges are no longer off vertically by half a chroma sample
- On variable refresh rate displays at speeds other than 1x, the refresh rate followed the original frame rate and dropped frames (24p at 1.25x on ProMotion dropped 1 frame in 5). It now follows the actual frame rate
- When the window was covered or on another Space, dropped frames in the statistics OSD and MCP `statistics` rose by tens per second although no visible frame was lost. These frames now count in `framesHidden` in MCP `statistics`
- Seeking during playback no longer makes Now Playing in Control Center and elsewhere show paused for a moment, and causes fewer late frames in the seconds after a seek
- When rendering fell behind while opening or seeking, the first or target frame could be skipped. It is now always shown first
- The MCP `command` tool could change `mcp.*` with `cycle` and `add`, letting an agent turn off or move the server it was connected to. Both are now refused, like `set`
- `flow -c` with a newline in the command (such as `flow -c $'pause\nstop'`) ran only the first line and reported success. Newlines and other control characters are now a usage error (exit code 64)
- `flow -c` with a command over 4096 bytes reported `no reply from Flow` (exit code 74). It is now a usage error (exit code 64), and other clients of the socket get `error: command too long`
- The MCP `command` tool's description left out `playlist-prev`, `playlist-next`, and Commands registered by modules. It is now generated from the player's Command catalog
- With no media open, `playlist-prev` and `playlist-next` (⌘← and ⌘→, `flow -c`, MCP `command`) did nothing but reported success. They now return `notLoaded`, like `play` and `pause`
- When the first Frame Graph node was skipped after an error or could not be created, the next node was skipped too if it did not accept the decoder's output layout. Flow now switches to a decoder with that layout and keeps the node
- With hardware decoding, switching to a Frame Graph node that needs more surrounding frames rebuilt the decoder. VideoToolbox manages its own buffers, so the decoder is now kept
- Switching display modules with a Frame Graph active still checked the nodes' output against the old display. The graph is now rebuilt for the new one
- A program that connected to the `flow -c` socket without finishing its command made later `flow -c` calls wait for its timeout, or longer if it sent bytes slowly, and more than 8 waiting `flow -c` calls wrongly reported that Flow was not open. Connections are now read separately and closed if a line is not finished within 2 seconds
- With Swift modules built against different versions of `flow_module.h` loaded together, generic code could take the size of a grown struct from the other module and read or write out of bounds. Tags of structs with `size` now carry a layout revision (such as `FlowHost_r1`), so each has its own type metadata. Built modules still load. C and C++ must use the typedef name (`FlowHost`), not `struct FlowHost`
- With Reduce Motion on, expanding a node's parameters on the Processing page of the Settings window is no longer animated
- Changing the node list on the Processing page of the Settings window no longer deletes comments inside the list in `settings.json`, replaces invalid values of other items with defaults, or overwrites what another editor just saved. A list with an invalid item no longer appears empty and loses its items when a node is added
- Node rows on the Processing page of the Settings window can be selected from the keyboard (Space or Return) and removed with Delete

## [0.1.0] - 2026-12-03

### Added

- `flow-module`, a command line tool for module authors (`brew install xlanstar/tap/flow-module`): creates Swift or C module packages, builds, packages, and checks a `.flowmodule`, and loads it in a new Flow to try it (see `docs/module-sdk.md`)
- `FlowModuleSDK`, the Swift SDK for modules (from `github.com/xlanstar/flow-module-sdk` with SwiftPM): write media sources, demuxers, and video, audio, and subtitle decoders in Swift. `FlowModuleSDKTesting` tests modules without Flow (see `docs/module-sdk.md`)
- Third-party modules (preview): launch Flow.app with `--module <directory>` to load `.flowmodule` bundles that implement a media source, demuxer, or video, audio, or subtitle decoder through the C ABI (`flow_module.h`; ABI 0 may change). A module that crashes Flow while loading is added to `modules.disabled` at the next launch (see `docs/cli.md`)
- SVP interpolation: with SVP 4 Mac and VapourSynth installed, SVP Manager controls Flow as it does mpv and IINA. It interpolates frames with your SVP profile (such as 24 → 60 fps) and switches scripts when the video changes; profiles and the on/off switch are in SVP Manager. Flow uses `/tmp/mpvsocket` or `/tmp/iinasocket`, which SVP polls by default, whichever no other player holds; see the VapourSynth page of the Settings window
- VapourSynth scripts can read mpv's `container_fps` (the input frame rate), so scripts written for mpv work unchanged
- GPU time per frame of each Display Graph node, on the Processing page of the Settings window (User Shaders rows and Pipeline), in the statistics OSD, and in MCP `statistics`. Nodes that share a pass with built-in steps are marked as a total, and every frame is measured only while you look. If a node's pass, or all passes of a user shader together, takes longer than one frame is shown for many frames in a row, that node or shader is bypassed. Playback continues, the row, Pipeline, and OSD give the reason, and Flow tries again when the list or a parameter changes
- User Shaders on the Processing page of the Settings window: import `.glsl` and `.metal` files with Import… or by dropping them, then turn them on, drag to reorder, and remove them. Rows show their `//!HOOK` as tags and why a shader is skipped, such as a compile error or a hook that does not run. Select a row to change its `//!PARAM` values, which apply at once, playing or paused. Parameters with the same name are shared by all shaders, and those without limits use a number field
- Processing page in the Settings window (Preprocessing appears when VapourSynth is installed): add, remove, reorder, and bypass Frame Graph nodes and change their parameters. Each row shows the time per frame, the output frame rate if it changes, and why the node is skipped or bypassed, such as a script error or timeout. Pipeline is a read-only list of the current video's Frame Graph segments and the nodes at each Display Graph hook, with their pass or why they are skipped
- The statistics OSD and MCP `statistics` list the output frame rate and skipped nodes of each Frame Graph segment, the hook and pass of each Display Graph node, and skipped user shaders with the reason
- User shaders: put mpv-format `.glsl` files, or `.metal` files for the Flow Shader ABI, in `~/Library/Application Support/dev.lanstar.flow/Modules/dev.lanstar.flow.user-shaders/`. Enable them in order, in any mix, with `render.user-shaders` in `settings.json`, and set `//!PARAM` values with `render.user-shader-opts`. `//!TEXTURE` constant textures (such as RAVU's weights) work. FSRCNNX, RAVU, Anime4K, ArtCNN, KrigBilateral, and SSimSuperRes match mpv's output. Changes apply during playback, and a shader that fails to compile is skipped without interrupting it (see `docs/architecture/modules.md#usershaders`)
- VapourSynth scripts: add a "VapourSynth Script" node under Preprocessing on the Processing page of the Settings window and import a `.vpy` script to process video before display, such as deinterlacing, removing 3:2 pulldown, or changing the frame rate. The VapourSynth page also manages scripts. A script that fails or times out is skipped, and playback continues. Flow uses VapourSynth from Homebrew (installed with the Cask; with the DMG, run `brew install vapoursynth`). Set another path on that page or with `vapoursynth.path`
- The window can be any size, with the video centered and black bars around it. Maximizing fills the screen, and rotating keeps the window as it is. Keep Video Aspect Ratio (`window.keep-aspect`) on the Interface page of the Settings window locks the shape again
- Frame stepping: `,` and `.` pause and show the previous or next frame (`frame-step -1`, `frame-step`; same keys as mpv)
- ⌘K rotates the picture 90° clockwise (`cycle video.rotate`)
- ⌘← and ⌘→ open the previous or next media file in the same folder, sorted by file name, and resume it from the playback history (`playlist-prev`, `playlist-next`)
- MCP `command` tool: runs one command line, the same as `flow -c` and shortcuts (such as `cycle video.rotate`)
- App icon
- HDR10 and HLG video plays at HDR brightness on displays with EDR, tone mapped by the system
- Double-click the video to enter or leave full screen
- Scaling section in the adjustments panel: scaler, scaling light, and sharpening strength
- Rotate the picture in the adjustments panel with buttons for 0°, 90°, 180°, and 270°. The Video page of the Settings window uses the same buttons
- HDR tone mapping options (`render.tonemap`): `auto` (default, the system), `system`, or `bt2390` (Flow maps with BT.2390 to the display's current EDR headroom). The statistics OSD and MCP `statistics` show the tone mapping in use
- Dither (`render.dither`): adds ordered dither when writing to an 8-bit or 10-bit picture after color adjustments, a scaler, or tone mapping, which avoids banding in gradients. `ordered` also dithers unprocessed video, and `no` turns it off
- Drag the control bar to another place. The position is kept after quitting; double-click its background to put it back
- MCP server: AI agents can open files, play, pause, seek (also relative), change the volume, speed, rotation, and full screen, and read the playback state (off by default, see `docs/mcp.md`)
- Command line tool `flow`: opens files from the terminal (`--start`, `--pause`, `--fullscreen`), or runs a Command in the running Flow with `-c` (such as `flow -c seek -10`). The Homebrew Cask links it into `PATH`. `flow://open?url=…` links work too (see `docs/cli.md`)
- Statistics OSD (press I): the decoder and presenter in use, source chroma and bit depth, decoder output layout, color and HDR metadata, display format, GPU time, dropped and late frames, and presentation latency
- Traditional Chinese interface: menus, the control bar, error messages, and the statistics OSD follow the system language, in English or Traditional Chinese
- MCP `statistics` tool: reads displayed, dropped, and late frames, audio underruns, presentation latency, the number of display passes and GPU time, the implementations in use, and the video's source, decoder output, and display formats
- Settings file `~/.config/flow/settings.json` (comments allowed): starting values for volume, mute, speed, rotation, the statistics OSD, and the MCP server. Changes apply on save, and errors are listed in a message (see `docs/settings.md`)
- Custom shortcuts in `~/.config/flow/input.conf`, in mpv's format: replace or add keys, or remove a default with `ignore`. Menus and control bar hints update on save
- Settings window (⌘,), laid out like System Settings, with the pages General, Interface, Video, Audio, Subtitles, Shortcuts, MCP, and Modules in the sidebar. It changes every key of `settings.json` in the file itself, keeps your comments and order, and follows edits made to the file
- Search in the Settings window: type a setting's name, a `settings.json` key, or a shortcut above the sidebar to list only the pages that contain it
- Seek bar thumbnails: hovering over the seek bar shows the time and a thumbnail of the nearest keyframe (HDR converted to SDR). A separate low-priority decoder makes them, so playback is not affected. Turn them off in the Settings window or with `window.thumbnails`
- Loudness normalization (in the Settings window or `audio.normalize`, off by default): measures loudness by EBU R128 during playback and adjusts the volume to -18 LUFS, without clipping when it raises it
- `sub.track` selects an embedded subtitle track (readable and writable from MCP). When a file opens, the track follows the system's preferred languages; if a track's language does not give the script or region, its title decides (such as `繁體中文`, `CHT`, or `Português (Brasil)`). If none fits, Flow uses the track with the default flag
- `playback.tracks`: MCP reads the list of video, audio, and subtitle tracks (codec, language, title, default flag, and whether it is selected). Codec names match `ffprobe -codecs`
- `playback.schemes`: MCP reads the URL schemes that `load` can open. MCP `load` accepts any scheme a module registers, not only local files
- The statistics OSD and MCP `statistics` list the subtitle decoder and renderer
- `Subtitles` menu: turn subtitles off or choose a track by language and title. J and ⇧J switch to the next and previous track, as in mpv
- Embedded subtitles in MP4 and MOV (mov_text) are shown, drawn by libass. On HDR video they stay at SDR white, so they do not glare
- Color adjustments: brightness, contrast, saturation, and gamma (-100 to 100) with keys 1 to 8, as in mpv, or the `Video` menu. Starting values are in the Settings window or `settings.json`, and MCP can change them. They work as in mpv; on HDR video they are relative to SDR reference white, so the effect matches SDR
- HEVC 4:2:2 and 4:4:4 (8-bit and 10-bit) and monochrome video play with hardware decoding (M4 Max)
- Subtitle adjustments, like mpv's `sub-delay`, `sub-scale`, and `sub-pos`: delay (Z and ⇧Z, 0.1 seconds each), size (⇧F and ⇧G), and position (R and ⇧R). They are in the `Subtitles` menu and available to MCP. Starting values for size and position can be set in `settings.json`
- ProRes 422 (Proxy, LT, HQ), 4444, and 4444 XQ play with hardware decoding, or the system's software decoder on chips without a ProRes hardware decoder. 4444 is shown in 10-bit without its alpha
- VP9 (MP4, Profile 0 and 2, 8-bit and 10-bit 4:2:0) plays with hardware decoding, including alt-ref frames and HDR10 (PQ)
- Open MKV and WebM (including VP9 and Opus), and Ogg, FLAC, MP3, and WAV audio files. Vorbis audio is supported. Rotation, pixel aspect ratio, and HDR10 metadata in MKV are applied
- Open MPEG-TS (`.ts`, `.m2ts`, `.mts`), AVI, and FLV: H.264 and HEVC use hardware decoding, and HDR10 metadata is applied. Time in MPEG-TS starts at 0
- Embedded ASS/SSA, SRT, and WebVTT subtitles in MKV are shown. libass draws ASS with all styles and effects, using the fonts in the MKV. Seeking into the middle of a line shows it at once
- Adjustments panel: the control bar's adjustments button opens it on the right of the picture; press it again or Esc to close it. During playback, sliders change brightness, contrast, saturation, gamma, and the subtitle track, delay, size, and position, and show the values. Controls that differ from the default have a reset button; double-clicking a slider resets it too
- Software decoding (FFmpeg): VP8, MPEG-1/2, MPEG-4 Part 2, H.264 High 10, 4:2:2, and 4:4:4 (up to 10-bit), and VP9 Profile 1 and 3 (4:2:2, 4:4:4). Frames are decoded straight into memory the GPU can read, without copies. When a hardware decoder cannot be created or fails midway, H.264, HEVC, and VP9 continue with software decoding
- AV1 (8-bit and 10-bit, with HDR10 and film grain) plays with dav1d software decoding, straight into memory the GPU can read, without copies
- Turn modules off: list their ids in `modules.disabled` in `settings.json` (such as `dev.lanstar.flow.libass`); it applies on save. A module that alone provides a required function stays on. MCP can read `modules.list` (whether each module is on, and why) and write `modules.disabled`
- High-quality scalers: Lanczos, EWA Lanczos, Spline36, Catmull-Rom, and Mitchell, chosen with `render.scale` (the default stays bilinear). `render.scale-light` sets the scaling light; by default upscaling uses sigmoid light and downscaling linear light, as in mpv
- Video page in the Settings window: starting values for rotation, color adjustments, scaler, scaling light, sharpening, HDR tone mapping, and dither. The choices include those provided by modules
- Shortcuts page in the Settings window: lists every shortcut and your changes in `input.conf`. Add, edit, remove, or restore shortcuts; the page writes to `input.conf` and keeps your comments and order
- Modules page in the Settings window: turn modules on and off (`modules.disabled` in `settings.json`), and see why a module cannot be turned off, could not start, or needs a restart. A Restart button is there when one is needed
- Adaptive sharpening after scaling (CAS), with the strength set by `render.sharpen` (off by default)
- Now Playing and media keys: Control Center and the menu bar show the file name, progress, and state. Media keys, Control Center, and headphones can play, pause, skip 10 seconds back or forward, and change the position
- About Flow window: version, license, third-party notices, and where to download the source code of FFmpeg and FriBidi (LGPL)
- Resume: a partly watched file continues from where you stopped. A file that finished, or stopped near the end, starts from the beginning. The playback history is in `~/Library/Application Support/dev.lanstar.flow/`
- Each file remembers the speed, volume, mute, rotation, color, and subtitle size and position you set during playback and uses them when reopened, like mpv's watch later
- Play AC-3, E-AC-3, DTS, and TrueHD audio (multichannel is downmixed to stereo)

### Improvement

- Independent passes of user shaders run in parallel on the GPU, so multi-pass shaders such as Anime4K take about 2 to 5% less GPU time per frame
- The statistics OSD is easier to read: larger text, a darker background, a name before each value (such as primaries, transfer, matrix, and range), and aligned sections for video, color, display, output, audio, subtitles, and input. In short windows it splits into 2 or 3 columns
- Subtitles use less CPU: those without animation are drawn only when the line changes, not laid out again every frame
- Turning a module off during playback switches to other modules without reopening the file. The decoder, audio output, subtitle renderer, and display change at once and keep the playback position and pause state; turning the module on switches back
- 10-bit SDR video in full screen goes straight to the display hardware (Metal HUD shows Direct), instead of being composited on the GPU by WindowServer every frame
- Flow.app is 2.1 MB smaller (13.4 → 11.3 MB), and the DMG uses LZMA, so the download is about 25% smaller
- The main executable is another 0.36 MB (about 7%) smaller: the subtitle layout libraries leave out unused features, with no change to subtitles, and the interface and settings are compiled for size
- The main executable is another 0.39 MB (about 8%) smaller, with no change to the playback code: no reflection data for C types in the decoder and subtitle modules, a shared logging function, no unused Hashable and Codable on contract types, no benchmark-only probes, and shared generic code between modules
- Showing subtitles, adjusting colors, or using a scaler for the first time no longer pauses the picture: the GPU programs are prepared in the background during playback
- The title at the top of the window is a capsule like the control bar, around the window buttons and title, instead of a gradient
- The statistics OSD shows "Loading statistics…" when a file opens, then the data as soon as it is there, instead of an empty box for about 1 second. The panel's width no longer jumps when numbers gain or lose digits
- Stepping forward uses the next decoded frame instead of decoding from the keyframe each time, so holding `.` moves continuously
- GPU driver memory during playback is about 65 MB lower (225 → 160 MB)
- The display pass takes about 25% less GPU time when upscaling (such as 1080p in full screen on 4K)
- Audio output uses less CPU: at normal speed it goes straight out, without the time stretch and mixer nodes, and the device IO buffer is 1024 frames
- The video decoder keeps 8 surfaces instead of 12, which saves about 150 MB in the decoding service when playing 4K HEVC
- Stopping, changing videos, or opening an audio-only file frees the previous video's frames at once: about 190 MB less in the decoding service after 4K HEVC 10-bit
- Fewer allocations on the display thread during playback: GPU time is measured once every 16 frames, which saves 5 allocations on the others. It is still measured every frame while the statistics OSD is open or MCP reads the statistics
- With multi-pass drawing such as scalers, resizing the window or adjusting colors no longer reallocates GPU memory each time (about 66 MB for 4K video with a scaler), and the display thread makes 2 fewer allocations per frame
- ProMotion displays pick a refresh rate from the video's frame rate (such as 24 Hz for 24p at 120 Hz) and pick again when the display changes
- Playback uses less CPU: reading and decoding run in batches, and HDR hardware decoding no longer creates a color space for every frame. 4K HDR 60p, with the decoding service: about 20% → 13% (M4 Max)
- Monochrome video is decoded in VideoToolbox's native luma-only layout, so the decoding service no longer fills in chroma and runs about 45% fewer instructions per frame (M4 Max)
- HDR playback uses less GPU in the system compositor (WindowServer): 4K HDR10 60p about 15% → 5% (M4 Max)
- Opening a video from Finder hands the first frame to the system about 90 ms sooner (about 350 → 260 ms, M4 Max)
- Pressing ← and → repeatedly adds to the target of the seek in progress, as in mpv, whatever the picture's position
- When a file cannot be played or shown, the error details (MCP and log) say why each decoder and presenter does not support it (such as `12-bit is not supported`)
- With multi-pass drawing (scalers, nodes) and subtitles, the picture kept for redrawing subtitles is 10-bit when the output is 8-bit, which halves its GPU memory and bandwidth (about 66 → 33 MB at 4K)

### Fixed

- When the audio ends before the picture, the rest of the picture no longer plays slightly fast or slow (up to 0.5%)
- `framesRendered` in MCP `statistics` no longer counts frames that were not sent to the display because there was no drawable or the GPU was busy
- Dropped frames in the statistics OSD and MCP `statistics` were too low. Frames replaced by the next one before being drawn now count, whether there was no drawable, the GPU was busy, or the display thread was catching up after a stall
- Loud passages could exceed full scale and clip when downmixed to stereo. Peaks are now limited after decoding
- M2TS files with a Blu-ray LPCM track, or AAC in a private stream (such as `.m2ts` files made with `ffmpeg -c copy`), had picture but no sound. They now play
- Stepping forward quickly past the frames already read while paused no longer sometimes steps one frame too far under heavy system load
- The playback time no longer sometimes jumps back briefly when playback starts under heavy system load; pausing then left it at an earlier position
- When a Frame Graph node failed and was skipped during a seek, the picture sometimes went back one frame after the landing point and that frame was processed again
- Switching to a video decoder with a different output layout no longer processes frames one extra time with a Frame Graph active
- After a change in the Settings window (such as resetting a slider), the value and the player no longer sometimes jump back briefly to the old value under heavy system load
- After stepping forward, the playback time no longer sometimes stays at the previous frame under heavy system load
- After seeking or stepping while paused, the playback time no longer sometimes stays at the seek target instead of the frame on screen under heavy system load
- Changing the speed during a seek while paused no longer sometimes leaves the playback time at the seek target instead of the frame on screen
- Seeking while paused with the window covered no longer sometimes leaves the playback time at the seek target instead of the frame on screen under heavy system load
- When playback starts after seeking, resuming, or stepping, the playback time no longer jumps back before the sound begins (about 0.2 seconds with Bluetooth headphones)
- In a video without audio, or whose audio has ended, changing the speed before the picture appears after a seek no longer sometimes keeps the old speed until the next pause, seek, or speed change
- Late frames in the statistics OSD and MCP `statistics` no longer include steady presentation latency. With a heavy shader that delayed every frame by one refresh, the count rose at the frame rate although playback was smooth and dropped nothing. Only frames later than the usual latency count now
- Quitting Flow no longer flashes an empty "No Video" picture over the video
- Window › Minimize (⌘M) and File › Close (⌘W) no longer turn off when the control bar hides
- When the clock in MPEG-TS resets midway (a program change, an edit, or joined files) or wraps, the playback time and seeking no longer jump and the duration is right. The parts are joined into continuous time, and audio and video stay in sync
- The picture no longer changes size or distorts while you resize the window or rotate the picture
- Several seeks in a row while paused (two or three in long-GOP videos) no longer stop the picture from updating until playback resumes
- While dragging the seek bar (keyframe seek), subtitles match the keyframe on screen instead of first showing those of the target time
- `cycle video.rotate` and `cycle` on `render.*` options reported invalid value. They now rotate 90° clockwise and go through the options in order
- `flow -c` and MCP gave different messages for the same error. Both now use the same English sentence
- Switching between 1x and other speeds froze the interface for about 0.3 to 0.5 seconds (Bluetooth headphones), cut the sound, and moved the picture back. It now takes effect at once without a break in the sound
- With Bluetooth headphones, starting playback or resuming after a pause no longer freezes the interface for about 0.15 to 0.3 seconds
- Opening a file that cannot be played (such as one that is not media) unloaded the video that was playing. The video now stays, and the error is shown
- Changing `video.rotate` during playback now adjusts the window's shape
- When opening or playback fails, the message explains why instead of showing an internal error string (such as `allCandidatesFailed(...)`)
- After sleep and wake or a GPU switch, video continues from the current position instead of stopping until the next keyframe
- After a file fails to open, the playback position and duration no longer show those of the media it replaced
- Clicking play/pause no longer changes the button's width, which shifted the time text and made the seek bar jump in length
- Closing or switching videos now frees the audio decoder and its buffers
- When video decoding fails and no other decoder can take over, the error message includes the reason
- A file read error now shows an error instead of being treated as the end of playback
- When audio cannot be decoded during playback, Flow tries other audio decoders, then plays only the picture (audio-only files show an error). Seeking no longer retries the decoder that failed
- HDR (PQ and HLG) video in Display P3 and other gamuts besides BT.709 and BT.2020 was shown with an SDR curve, with wrong brightness and color
- Display P3 SDR video used the sRGB curve, unlike the BT.709 curve of other video
- After switching to an audio device with a different sample rate or channel count, the system converted the format on the real-time audio thread. The decoder now resamples to the new device's format
- When every replacement decoder fails during playback, the error details now include the decoders that failed while loading
- The media source in the statistics OSD and MCP `statistics` was the first implementation of the scheme, not the one that opened the file
- Switching subtitle tracks during playback no longer sometimes stalls audio and video when the new track's components are slow to create
- H.264 and HEVC with very deep reordering (such as low-resolution video that does not state its reorder depth) no longer lose the frames over the queue's limit when many come out at once at a keyframe or the end
- Translucent edges of subtitles over super-white picture (limited range above white) were too bright. They are now blended with the values shown
- H.264 and HEVC video with missing or wrong timestamps (such as PTS equal to DTS despite B-frames) played out of order or got stuck. Flow now plays it in the stream's display order and corrects the timestamps, as mpv does
- With a presenter that does not support subtitle compositing, later changes to scaling, rotation, and color adjustments no longer stop working
- With slow file reads, dragging the seek bar continuously no longer sometimes skips the last position and stops playback until the next seek
- In files with poorly interleaved audio and video, one track no longer sometimes runs dry and stalls while the other track's read buffer is full
- Switching to an audio device with a different format (also while audio decoding fails) no longer sometimes starts two audio decoders, which lost the sound and could hang when closing the video
- Going back to the original subtitle track, or turning subtitles off, before a track switch finishes no longer ends on the track chosen in between
- Pausing or seeking while the audio corrects the clock no longer sometimes lets the position run on after the pause or return to the old position after the seek
- Switching or resetting decoders (sleep and wake, a GPU switch) or changing to an audio device with a different format no longer reports a seek to MCP and the log (a `seek` Event, and `playback.state` briefly `seeking`), and no longer leaves `ended` when it happens after playback finished
