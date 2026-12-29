# MCP

> Let AI agents (Claude Code and other MCP clients) control Flow: open files, play, seek, set Properties such as volume, playback speed, and full screen, and read the playback state and statistics.

Flow has a built-in MCP server at `http://127.0.0.1:17996/mcp` (Streamable HTTP). Every tool goes through `PlayerAPI` (Commands, Properties, and statistics), as the UI and shortcuts do.

## Enable

The server is off by default. Turn it on from the MCP page of the [settings window](settings.md#settings-window), or in [`settings.json`](settings.md#settingsjson):

```jsonc
{
    "mcp.enabled": true,
    "mcp.port": 18000,   // optional, default 17996
}
```

Changes apply at once: the server starts, stops, or moves to the new port.

- Flow must be open. Once enabled, the server starts with Flow.
- If the port is taken, the server does not start and the error goes to the system log (see [Troubleshooting](#troubleshooting)).
- Agents cannot change `mcp.*` with `set` or `command`, so they cannot turn off or move the server they use.

## Connect

The examples name the server `flow`. If you changed `mcp.port`, change the port in the URL.

### CLI

```sh
claude mcp add --transport http flow http://127.0.0.1:17996/mcp   # Claude Code
codex mcp add flow --url http://127.0.0.1:17996/mcp               # Codex CLI
gemini mcp add --transport http flow http://127.0.0.1:17996/mcp   # Gemini CLI
pi mcp add flow --url http://127.0.0.1:17996/mcp                  # Pi
```

### Config file

| Client | File | Content |
|---|---|---|
| Cursor | `~/.cursor/mcp.json` | `{"mcpServers":{"flow":{"url":"http://127.0.0.1:17996/mcp"}}}` |
| VS Code (Copilot) | `.vscode/mcp.json` | `{"servers":{"flow":{"type":"http","url":"http://127.0.0.1:17996/mcp"}}}` |
| Windsurf | `~/.codeium/windsurf/mcp_config.json` | `{"mcpServers":{"flow":{"serverUrl":"http://127.0.0.1:17996/mcp"}}}` |
| opencode | `opencode.json` | `{"mcp":{"flow":{"type":"remote","url":"http://127.0.0.1:17996/mcp"}}}` |

If the file already lists other servers, add only the `flow` entry.

### stdio-only clients

Clients that only support stdio, such as Claude Desktop, connect through [`mcp-remote`](https://www.npmjs.com/package/mcp-remote). For Claude Desktop, edit `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{ "mcpServers": { "flow": { "command": "npx", "args": ["-y", "mcp-remote", "http://127.0.0.1:17996/mcp"] } } }
```

For any other client, enter the URL as its documentation says.

## Tools

Every tool except `statistics` returns the [playback state](#playback-state), so the agent sees the result.

| Tool | Arguments | Description |
|---|---|---|
| `load` | `url`: absolute path of a local file (`~` allowed), or a URL whose scheme is in `playback.schemes` (such as `https://`) | Open and play from the beginning, replacing the current media. If it cannot be opened (no such path, server error, not a media file), the tool returns an error and the current media stays |
| `play` | - | Resume; after the end, play from the beginning |
| `pause` | - | Pause |
| `stop` | - | Unload the media |
| `seek` | `seconds`: >= 0; `relative`: if `true`, `seconds` is an offset and may be negative (default `false`); `mode`: `exact` (default) or `keyframe` | Clamped to the media. A relative seek counts from the target of the seek in progress, so repeated calls add up. `exact` shows the target frame; `keyframe` goes to the keyframe before it, which is faster |
| `command` | `command`: one command line, such as `cycle video.rotate`, `add audio.volume -5`, or `frame-step -1`; quote arguments with spaces | The same as [`flow -c`](cli.md#command). Its description in `tools/list` lists every Command with its usage, those of modules included |
| `set` | `property`, `value` | Set a writable Property; see below |
| `status` | - | Read the playback state |
| `statistics` | - | Read the [statistics](#statistics) instead of the playback state |

`set` takes every writable Property in the [list](properties.md#list) except `mcp.*`; its description in `tools/list` gives each one's type and range. `value` is:

- a JSON number (whole for an integer Property), Boolean, or string;
- an array of strings (`modules.disabled`) or of objects (`render.frame-nodes`, `render.display-nodes`; for types and parameters see `render.node-types`);
- `null` to turn an optional Property off, such as subtitles with `sub.track`.

Values such as volume and color are clamped to their range; `video.rotate` must be a multiple of 90.

**Errors**: wrong arguments and failed commands return a result marked `isError` with the reason, so the agent can correct the call. Command errors read as in `flow -c`, such as `invalid value for audio.volume`. Player errors read `code: message (detail)`, such as `notLoaded: No file is open.` for `play`, `pause`, or `seek` without media; for the codes see [Errors](architecture/player-api.md#errors). Messages are always in English.

**Hints**: `status` and `statistics` are marked read-only (`readOnlyHint`) and the other tools non-destructive (`destructiveHint: false`), so a client can decide when to ask the user.

## Playback state

The value of every Property by name (see [`properties.md`](properties.md#list)). In this example, `render.*`, `vapoursynth.path`, and all but one module are left out:

```json
{"audio.mute":false,"audio.normalize":false,"audio.passthrough":false,"audio.volume":100,"mcp.enabled":true,"mcp.port":17996,"modules.disabled":[],"modules.list":[{"id":"dev.lanstar.flow.file","isActive":true,"isDisabled":false,"name":"File","needsRestart":false,"onlyProviderOf":[]}],"playback.duration":90,"playback.error":null,"playback.path":"/Users/me/Movies/clip.mp4","playback.paused":false,"playback.position":12.346,"playback.rate":1,"playback.schemes":["dav","davs","file","http","https","smb"],"playback.seekable":true,"playback.state":"playing","playback.tracks":[{"codec":"h264","isDefault":true,"isSelected":true,"kind":"video","number":1},{"codec":"aac","isDefault":true,"isSelected":true,"kind":"audio","language":"eng","number":1},{"codec":"mov_text","isDefault":true,"isSelected":true,"kind":"subtitle","language":"eng","number":1},{"codec":"mov_text","isDefault":false,"isSelected":false,"kind":"subtitle","language":"eng","number":2,"title":"SDH"}],"sub.delay":0,"sub.pos":100,"sub.scale":1,"sub.track":1,"video.brightness":0,"video.contrast":0,"video.display-size":{"height":1080,"width":1920},"video.gamma":0,"video.rotate":0,"video.saturation":0,"video.sync":"display-resample","window.fullscreen":false,"window.keep-aspect":false,"window.statistics":false,"window.thumbnails":true}
```

- Times are in seconds. `playback.duration` is `null` if unknown.
- To pick subtitles, `set` `sub.track` to the `number` of a subtitle track in [`playback.tracks`](properties.md#playback), or to `null` for off. `language` and `title` are absent if the file does not give them.
- To disable modules, `set` `modules.disabled`. For the fields of `modules.list` see [`properties.md`](properties.md#modules).
- `playback.error` is `null` unless `playback.state` is `error`: `{"code":"readFailed","message":"Reading the file failed.","detail":"..."}`.

## Statistics

`statistics` returns totals since Flow started, across files, with the field names of [`PlayerStatistics`](architecture/player-api.md#statistics). Subtract two calls for an interval. It also gives the implementations in use and the video format:

```json
{"components":{"audioDecoder":"ffmpeg-audio","audioOutput":"avaudio","demuxer":"ffmpeg","displayRuntime":"metal4","mediaSource":"file","presenter":"metal.layer","subtitleDecoder":null,"subtitleRenderer":null,"videoDecoder":"videotoolbox"},"display":{"decodedSurfaceBytes":25067520,"decodedSurfaces":8,"framesRedrawn":0,"framesSkipped":0,"framesSubmitted":2160,"gpuErrors":0,"gpuFrames":2160,"lastGPUTime":412000,"lastPassCount":1,"maxDecodedSurfaces":8,"maxInFlight":2,"passesEncoded":2160,"surfaceMismatches":0,"totalGPUTime":884736000},"frameSegments":[],"nodes":[...],"planPassCount":1,"planRedrawPassCount":0,"playback":{"audioOverflowFrames":0,"audioUnderruns":0,"framesDropped":0,"framesHidden":0,"framesLate":1,"framesOverflowed":0,"framesPresented":2159,"framesRendered":2160,"presentationLatency":16842000},"prereadFrames":0,"sync":{"audioSpeed":1.00095,"mode":"display-resample","slips":0,"videoSpeed":1.001,"vsyncsPerFrame":5},"video":{...}}
```

Fields named `...Time`, `time`, and `presentationLatency` are in nanoseconds.

**`playback`**

| Field | Meaning |
|---|---|
| `framesRendered`, `framesPresented` | Frames sent to the display; frames that reached the screen |
| `framesDropped` | Skipped by frame selection, or replaced before being drawn |
| `framesHidden` | Consumed without drawing while vsync stopped, such as with the window covered; not in `framesDropped` |
| `framesOverflowed` | Dropped because the frame queue was full |
| `framesLate` | Shown late (see [Clock and A/V sync](architecture/engine.md#clock-and-av-sync)) |
| `audioUnderruns`, `audioOverflowFrames` | Audio callbacks that ran out of samples; audio frames dropped because the buffer was full |
| `presentationLatency` | Estimated delay from the expected presentation to the screen |

**`sync`**

| Field | Meaning |
|---|---|
| `mode` | The mode in effect, `display-resample` or `audio` (see [`video.sync`](properties.md#video)) |
| `videoSpeed`, `audioSpeed` | Measured video speed and audio resampling ratio; 1 in `audio` |
| `vsyncsPerFrame` | Refreshes per frame, such as 5 or 2.5; `null` in `audio` |
| `slips` | Times the refresh grid was rebuilt from the clock |

**`display`**: counters of the display runtime; `null` before there is a picture, and back to 0 if the display connection is made again.

| Field | Meaning |
|---|---|
| `framesSubmitted`, `framesSkipped` | Frames given to the GPU; draw calls that drew nothing |
| `framesRedrawn` | Frames that only redrew subtitles on the same picture |
| `passesEncoded`, `lastPassCount` | Passes in total; passes of the last frame |
| `maxInFlight` | Most frames on the GPU at once |
| `gpuFrames`, `totalGPUTime`, `lastGPUTime` | Measured frames, their GPU time, and that of the last one. The average per frame is `totalGPUTime / gpuFrames`. Every frame is measured when calls are at most 2 seconds apart, else a sample |
| `gpuErrors` | Measured frames with a GPU error |
| `decodedSurfaces`, `decodedSurfaceBytes`, `maxDecodedSurfaces` | Decoded surfaces the runtime holds, their size, and the most so far |
| `surfaceMismatches` | Frames whose textures were not views of the decoded surface; 0 with [zero-copy](benchmark.md#zero-copy) |

**`planPassCount`** is the number of passes the current picture takes; `display.lastPassCount` equals it, unless the last frame only redrew subtitles. **`planRedrawPassCount`** is the number such a redraw takes, 0 if it redoes every pass.

**`components`**: ids of the implementations in use, `null` for one not in use, such as `subtitleRenderer` with subtitles off.

**`frameSegments`**: the Frame Graph's segments in order, bypassed ones included; empty without a Frame Graph. **`prereadFrames`** is the number of frames it has processed ahead.

| Field | Meaning |
|---|---|
| `runtime`, `nodes` | The runtime and the ids of its nodes |
| `bypassReason` | `null` while it runs |
| `outputFrames`, `time` | Frames output, and time spent in the segment, waiting for its input excluded. They count from 0 for each file and each change of `render.frame-nodes`, so check that both calls show the same segments before subtracting |
| `frameRate` | Output frames per second, which differ from the input's if the segment retimes; `null` if unknown |

**`nodes`**: first the nodes of `render.frame-nodes`, in list order; then those offered to the Display Graph, in the order they run; then the entries of `render.display-nodes` that made no node, such as a shader that does not compile. Without video, only the last.

| Field | Meaning |
|---|---|
| `id` | The node's id; for an entry that made no node, its `type` |
| `position` | `frame` or `display` |
| `type`, `entry` | The entry's type and its index in the list; `null` for a Display Graph node a module registered itself |
| `hook` | Display Graph hook, such as `main` or `plane(luma)`; `null` for Frame Graph nodes and entries that made no node |
| `segment` | Index in `frameSegments` of the segment it runs in or was bypassed in, else `null` |
| `pass` | Index of its display pass; `null` if skipped or in the Frame Graph |
| `skippedReason` | Why it is skipped, such as `bypassed`, `no node type ...`, or, for a hook that did not occur, `linear is not available`; `null` if it runs |
| `bypassReason` | Why a Display Graph node is bypassed for taking longer than a frame is shown, and when it is tried again; else `null` |
| `gpuFrames`, `gpuTime` | Measured frames and GPU time of its pass, from 0 for each new plan; measured as in `display` |
| `sharesPass` | The pass also has built-in steps, which `gpuTime` includes |
| `savesTexture` | It only saves a texture for other nodes and does not change the picture |

**`video`**: the result of format negotiation; `null` without video. Enumerations use Swift case names, such as `smpte2084`.

- `source`: the format as signaled by the container and stream: `codec`, `profile`, `size`, `chromaFormat` (such as `4:2:0`, `4:0:0`), `bitDepth`, `chromaBitDepth`, `color` (`unspecified` where not signaled), `hdr` (luminance in cd/m²; absent fields are left out, `null` if there is none), and `frameRate` (`null` if unknown).
- `pixelFormat`, `isNativeLayout`: the decoder's output layout, and whether it is the decoder's native one; `false` means the decoder converts (see [Decoding](architecture/engine.md#decoding)).
- `output`: `null` until the display is set up.
    - `size`, `pixelFormat`, and `color` of the drawable. In `color`, `dynamicRange` is `extended` for EDR, and `metadata` is what the system gets when `toneMapping` is `compositor`.
    - `sourceColor`: the source color used for conversion, with unspecified fields filled in.
    - `toneMapper`: what tone maps HDR: `system` (the compositor), `bt2390`, or a node id (see [`render.tonemap`](properties.md#rendering)); `null` for SDR.

`video` for a 4K HDR10 file:

```json
{"isNativeLayout":false,"output":{"color":{"dynamicRange":"extended","metadata":{"displayLuminance":[0.005,1000],"displayPrimaries":[[0.68,0.32],[0.265,0.69],[0.15,0.06],[0.3127,0.329]],"maxCLL":1000,"maxFALL":400},"primaries":"bt2020","toneMapping":"compositor","transfer":"smpte2084"},"pixelFormat":"rgb10a2Unorm","size":{"height":2160,"width":3840},"sourceColor":{"chromaLocation":"topLeft","matrix":"bt2020NCL","primaries":"bt2020","range":"limited","transfer":"smpte2084"},"toneMapper":"system"},"pixelFormat":"p010","source":{"bitDepth":10,"chromaBitDepth":10,"chromaFormat":"4:2:0","codec":"hevc","color":{"chromaLocation":"topLeft","matrix":"bt2020NCL","primaries":"bt2020","range":"limited","transfer":"smpte2084"},"frameRate":60,"hdr":{"displayLuminance":[0.005,1000],"displayPrimaries":[[0.68,0.32],[0.265,0.69],[0.15,0.06],[0.3127,0.329]],"maxCLL":1000,"maxFALL":400},"profile":2,"size":{"height":2160,"width":3840}}}
```

## Test with curl

```sh
curl -s http://127.0.0.1:17996/mcp -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"status"}}'
```

No `initialize` call or session is needed.

## Security

- The server listens on `127.0.0.1` only, so other machines cannot reach it.
- Host and Origin must be `127.0.0.1` or `localhost`, which blocks DNS rebinding from web pages.
- There is no authentication: while enabled, any program on this Mac can control Flow as you can from the UI. Disable it when you do not need it.

## Limitations

- No resources, prompts, or notifications; call `status` to see changes.
- No screenshots.

## Troubleshooting

```sh
lsof -nP -iTCP:17996 -sTCP:LISTEN                                     # is it listening?
log stream --predicate 'subsystem == "Flow" AND category == "FlowMCP"' # startup and error log
```

- Not listening: check that `settings.json` has no errors and `mcp.enabled` is `true`. If the port is taken, change `mcp.port`.
- Status 403: the request's Host or Origin is not local.
