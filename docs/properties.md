# Properties

> The player's Properties: design rules and behavior. For types, defaults, and ranges the code is authoritative: `BuiltinProperties.swift` in `FlowController` (built in) and `FrontendVocabulary+FlowUI.swift` in `FlowUI` (the app's). For the system behind them see [Commands and properties](architecture/player-api.md#commands-and-properties).

## Design

- **Names**: `category.name`, as in mpv. Swift uses static `PropertyKey` constants (`.audioVolume`), or the name with a `PropertyValue`.
- **Catalog**: only registered Properties exist. The registered `PropertyDescriptor` decides type, default, read-only, savable, and normalization; making another `PropertyKey` with the same name changes none of it.
- **Owners**: Properties the core reads or writes are built into `FlowController`, with their names in `FlowPlayerAPI`. The core does not know the others:
    - `FlowComposition` registers `modules.*`, `FlowEffects` `render.sharpen`, and `FlowVapourSynth` `vapoursynth.path`.
    - `FlowUI` registers what only the app uses: `window.fullscreen`, `window.keep-aspect`, `window.statistics`, and `mcp.*`.
    - Modules register theirs through `ModuleContext.vocabulary` (third-party modules through `register_property`, with names that start with the module id and a `.`). They go away when the module is disabled.
- **Not registered**: reading an unregistered Property returns a placeholder of its type (`false`, `0`, empty, or `nil`) until it is registered.
- **Writable or read-only**: a writable Property holds the user's intent, which the engine observes and applies. A read-only one reports state.
- **Writing**: a value is normalized, for example clamped to its range, then stored. An unregistered name, a read-only Property, or an invalid value throws `PropertyError`. By name, a number also writes an integer Property (if it is a whole number) or a time Property (seconds). Without media, values are stored and apply when a file opens.
- **Commands**: `set` writes text (`set sub.track no`), but not arrays or objects. `add` adds to a numeric Property. `cycle` toggles a Boolean, or moves to the next track (`sub.track`), choice (`video.sync`, `render.*`), or step (`playback.rate`, `video.rotate`). Tracks, choices, and rotation wrap around; `playback.rate` steps through the speeds of the control bar's menu and stops at the ends.
- **Observing**: observers run only when a value changes. SwiftUI views that read `value(of:)` update by themselves.
- **Saving**: a savable Property can be in [`settings.json`](settings.md#settingsjson) as its starting value. Changes at runtime are not written there; they stay when another file opens and end when Flow quits. The app also remembers some adjustments per file, which override the setting (see [Playback history](settings.md#playback-history)).

```swift
try player.set(.audioVolume, to: 50)
let token = player.observe(.playbackPosition) { position in ... }
```

To change them from the control bar and shortcuts see [`settings.md`](settings.md#playback-properties). MCP reads every Property and sets the writable ones except `mcp.*` (see [`mcp.md`](mcp.md#tools)).

## List

Defaults and ranges of savable Properties are in [`settings.json`](settings.md#settingsjson).

### Playback

| Property | Access | Behavior |
| --- | --- | --- |
| `playback.state` | Read-only | `idle` (no media), `loading`, `ready` (loaded, not started), `playing`, `paused`, `seeking`, `ended` (at the end, last frame kept), or `error`. For the transitions see [State machine](architecture/engine.md#state-machine-and-seeking) |
| `playback.path` | Read-only | Path of the open file, or the URL if it is not a file (mpv `path`). Set when loading starts; `nil` after `stop` or a failure. Media is open exactly while it is not `nil` |
| `playback.error` | Read-only | Why playback failed (a [`PlayerError`](architecture/player-api.md#errors)); not `nil` only while `playback.state` is `error` |
| `playback.position` | Read-only | Updated every 0.25 s during playback, and at once on pause, seek, and the end. Zero when a file opens, after `stop`, and after a failed load |
| `playback.duration` | Read-only | `nil` without media or when unknown |
| `playback.seekable` | Read-only | Whether the playback position can change (mpv `seekable`). `false` for a live stream, a server without range requests, and without media. Then `seek` and a backward `frame-step` throw `notSeekable`, playback goes on, and the app disables the seek bar and seek shortcuts |
| `playback.tracks` | Read-only | Video, audio, and subtitle tracks in container order (mpv `track-list`); see below. Set when a file opens, before `fileLoaded`, and again when the subtitle track switches; empty without media |
| `playback.schemes` | Read-only | URL schemes `load` opens (mpv `protocol-list`), in lowercase and sorted. The built-in modules open `dav`, `davs`, `file`, `http`, `https`, and `smb`; updated when modules are enabled or disabled |
| `playback.paused` | Writable | The user's intent to pause, not the playback state. `load` sets it to its `paused` argument, `false` by default, so a new file plays. At the end it becomes `true` and the last frame stays (mpv `keep-open`); setting it to `false` then restarts from the beginning. The `play` and `pause` Commands write it |
| `playback.rate` | Writable | Playback speed, 0.25 to 4; the pitch stays |

Each item of `playback.tracks` has:

| Field | Meaning |
| --- | --- |
| `kind` | `video`, `audio`, or `subtitle` |
| `number` | Position among tracks of its kind, from 1; for subtitles, the value of `sub.track` |
| `codec` | FFmpeg's codec name, as in `ffprobe -codecs` |
| `language`, `title` | As tagged in the file, if at all |
| `isDefault` | The container's default flag |
| `isSelected` | The track in use |

### Audio

| Property | Access | Behavior |
| --- | --- | --- |
| `audio.volume` | Writable | Volume in percent, 0 to 100 |
| `audio.mute` | Writable | Mutes without changing `audio.volume` |
| `audio.normalize` | Writable | Measures loudness during playback (EBU R128) and adjusts it to -18 LUFS. Boosts do not clip, and dynamics are not compressed. Multiplies with `audio.volume` (see [Loudness normalization](architecture/audio.md#loudness-normalization)) |
| `audio.passthrough` | Writable | Sends AC-3, E-AC-3, DTS, and TrueHD undecoded to a receiver or TV. Applies only while `playback.rate` is 1 and the audio output supports it; otherwise Flow decodes as usual. With passthrough, `audio.volume` and `audio.normalize` have no effect, and `audio.mute` sends silence (see [Passthrough](architecture/audio.md#passthrough)). Not in the settings window; set it in `settings.json` or through MCP |

### Video

| Property | Access | Behavior |
| --- | --- | --- |
| `video.rotate` | Writable | Clockwise degrees on top of the file's own rotation, a multiple of 90 (stored as 0, 90, 180, or 270). Updates `video.display-size`; with `window.keep-aspect` the window follows. `cycle` turns 90° clockwise, `cycle ... down` counterclockwise |
| `video.brightness` | Writable | -100 to 100, 0 for no change; adds `brightness/100` (mpv `brightness`). For HDR see [Built-in steps](architecture/rendering.md#built-in-steps) |
| `video.contrast` | Writable | -100 to 100; multiplies by `1 + contrast/100` around black (mpv `contrast`) |
| `video.saturation` | Writable | -100 to 100; -100 is gray (mpv `saturation`) |
| `video.gamma` | Writable | -100 to 100; positive values brighten the midtones, black and white stay (mpv `gamma`) |
| `video.sync` | Writable | What paces the video (mpv `video-sync`). `display-resample` shows every frame for the same number of refreshes and changes the speed of video and audio by at most 1%; the pitch moves with it, 1.7 cents for 23.976p. It needs a display whose top refresh rate is, within 1%, a whole or half-whole multiple of the played frame rate. Otherwise, with audio passthrough, or with `audio`, frames follow the audio clock and are dropped or repeated (see [Clock and A/V sync](architecture/engine.md#clock-and-av-sync)) |
| `video.display-size` | Read-only | Video size in pixels after pixel aspect ratio and rotation, `video.rotate` included; independent of the window. Set when a file opens, before `fileLoaded`; `nil` without media or video. The app sizes the window by it, and with `window.keep-aspect` locks the aspect ratio |

### Rendering

| Property | Access | Behavior |
| --- | --- | --- |
| `render.scale` | Writable | Scaler for enlarging and shrinking: `bilinear` (default), `auto` (the first of `render.scalers`), or an id of `render.scalers`. A missing id falls back to bilinear. No effect at 1:1 |
| `render.scale-light` | Writable | Light the scaler works in: `auto` (default, as mpv: sigmoid when enlarging, linear when shrinking, gamma for HDR), `linear`, `sigmoid` (linear for HDR), or `gamma`. Bilinear always uses gamma (see [Built-in steps](architecture/rendering.md#built-in-steps)) |
| `render.scalers` | Read-only | Ids of the scalers modules offer, in preference order: `lanczos`, `ewa-lanczos`, `spline36`, `catmull-rom`, `mitchell` with the built-in modules (see [Effects](architecture/modules.md#effects)) |
| `render.sharpen` | Writable | Sharpen strength after scaling, 0 (off, adds no step) to 100. Does not exist while `FlowEffects` is disabled |
| `render.tonemap` | Writable | What tone maps HDR: `auto` (default: the compositor where it can tone map the source, else the first of `render.tonemappers`, else `bt2390`), `system` (the compositor; `bt2390` where it cannot), `bt2390` (the graph's built-in curve), or an id of `render.tonemappers`; `bt2390` replaces a node that is missing or fails to bind. No effect on SDR. The path in use is `toneMapper` in the [statistics](mcp.md#statistics) |
| `render.tonemappers` | Read-only | Ids of the tone mapping nodes modules offer, in preference order |
| `render.dither` | Writable | Dither before writing the drawable: `auto` (default: only where the picture has more precision than the drawable; the first of `render.ditherers`, else `ordered` if it needs no extra pass), `no`, `ordered` (built in), or an id of `render.ditherers`; `ordered` replaces a node that is missing or fails to bind. Floating-point drawables are never dithered |
| `render.ditherers` | Read-only | Ids of the dither nodes modules offer, in preference order |
| `render.frame-nodes` | Writable | Frame Graph nodes (Preprocessing), run in order; see below |
| `render.display-nodes` | Writable | Display Graph nodes (Postprocessing); see below |
| `render.node-types` | Read-only | Node types the two lists can use, in preference order; see below |

Changing a `render.*` value recompiles the Display Graph; the read-only lists update when modules are enabled or disabled.

**Node lists**: `render.frame-nodes` and `render.display-nodes` are arrays of objects with `type` (an id of `render.node-types`), `bypass` (`true` turns the entry off), and the type's parameters. Invalid parameters take their defaults. An entry of a type that does not exist stays in the list and is skipped. Neither list is remembered per file.

- **`render.frame-nodes`**: if a change gives a different graph, Flow rebuilds it and processes again from the playback position (see [Frame Graph](architecture/rendering.md#frame-graph)). Its state is in `frameSegments` and `nodes` of the [statistics](mcp.md#statistics).
- **`render.display-nodes`**: each node runs at its hook, after nodes that modules register themselves, in list order within the hook. Skipped are entries of Frame Graph types, entries that cannot be created, and nodes at `scale`, `tonemap`, or `dither`, which their own Properties choose. Changed nodes are made in the background while unchanged ones are reused.
- **User shaders**: the type is `user-shader.<file name>` and the parameters are the file's `//!PARAM`s, set per entry (like mpv `glsl-shaders` and `glsl-shader-opts`). Plain and `DYNAMIC` parameters apply on the next frame; `CONSTANT` and `DEFINE` ones recompile the shader, with the old value until it is done (see [UserShaders](architecture/modules.md#usershaders)).

Each item of `render.node-types` has:

| Field | Meaning |
| --- | --- |
| `id`, `title`, `runtime` | The type's id, its name, and the runtime it runs on |
| `module` | Id of the module that offers it, as in `modules.list` |
| `graph` | `frame` or `display` |
| `addable` | `false` if the module writes the entry itself (such as SVP); the Processing page then does not offer it |
| `parameters` | For each: `name`, `title`, `kind` (`number`, `integer`, `boolean`, `choice`, or `file`), `default`, and by kind `minimum` and `maximum`, `choices`, or `extensions` and `files` (names of the imported files) |

It also updates when files are imported. For the rules see [Node types and parameters](architecture/rendering.md#node-types-and-parameters).

### Subtitles

| Property | Access | Behavior |
| --- | --- | --- |
| `sub.track` | Writable | Subtitle track number, 1 for the file's first; `nil` is off (mpv `sid`). Not savable. Loading picks the track in one of the system's preferred languages, else the first flagged as default, else `nil`. Changing it switches tracks without interrupting playback; Flow then writes the track in use and sends `trackSwitched`. It becomes `nil` if the number is beyond the file's tracks, there is no video, no decoder or renderer fits, or decoding fails (see [Track selection](architecture/subtitles.md#track-selection)). `cycle` goes through 1, 2, ..., off, and around; `down` goes back |
| `sub.delay` | Writable | Seconds subtitles show later; negative shows them earlier (mpv `sub-delay`). -3600 to 3600, to the millisecond. Not savable; stays when another file opens. Redraws at once, also while paused (see [Adjustments](architecture/subtitles.md#adjustments)) |
| `sub.scale` | Writable | Subtitle size factor, 0.1 to 10, to 0.01; 1 is the original size (mpv `sub-scale`). Also scales ASS effect text |
| `sub.pos` | Writable | Vertical position, 0 to 100: 100 is as authored (bottom of the picture), 0 the top (mpv `sub-pos`). Moves only bottom subtitles without an explicit position |

### Window

| Property | Access | Behavior |
| --- | --- | --- |
| `window.fullscreen` | Writable | The app applies it to the window and writes back the actual state, also after the green window button. Not savable; `false` by default |
| `window.keep-aspect` | Writable | Locks the window to the video's aspect ratio, `video.rotate` included (mpv `keepaspect-window`). `false` (default): the window can have any size, the video is centered with black bars, and rotating leaves the window as it is. Either way the window is sized to the video when a file opens. Turning it on shrinks the window to the picture |
| `window.statistics` | Writable | Shows the [statistics OSD](architecture.md#observability). Drawn only with media open; hidden, it reads no statistics |
| `window.thumbnails` | Writable | Shows the thumbnail of the nearest earlier keyframe while the pointer is over the seek bar. `false` releases the thumbnail decoder at once (see [Thumbnails](architecture/engine.md#thumbnails)) |

### MCP

| Property | Access | Behavior |
| --- | --- | --- |
| `mcp.enabled` | Writable | Starts and stops the [MCP server](mcp.md#enable). MCP itself cannot write `mcp.*` |
| `mcp.port` | Writable | Port of the MCP server, 1 to 65535; a change moves the server |

### Modules

| Property | Access | Behavior |
| --- | --- | --- |
| `modules.list` | Read-only | Every module, in preference order; see below. Updated when a module is enabled, disabled, or fails |
| `modules.disabled` | Writable | Ids of the disabled modules. A write enables and disables modules by the difference; at launch it is read first, so a disabled module is never created. A module with a non-empty `onlyProviderOf` stays active until another provides that kind (see [Enabling and disabling](architecture/modules.md#enabling-and-disabling)) |
| `vapoursynth.path` | Writable | VapourSynth's `libvsscript.dylib`; empty (default) finds the Homebrew install. A change searches again. Does not exist while `FlowVapourSynth` is disabled (see [VapourSynth](architecture/modules.md#vapoursynth)) |

Each item of `modules.list` has:

| Field | Meaning |
| --- | --- |
| `id`, `name` | The module's id and name |
| `version` | Third-party modules only |
| `source` | Third-party modules only: `file`, `github:<owner>/<repo>`, `catalog` (Community Modules), or `development` (`--module`) |
| `placement` | Third-party modules only: place in the preference order, as in the manifest: `"first"`, `"last"`, `{"before": id}`, or `{"after": id}` (see [Installation](architecture/modules.md#installation)) |
| `isDisabled` | It is in `modules.disabled` |
| `isActive` | Its components are registered |
| `needsRestart` | It was uninstalled or updated while running; done after a restart |
| `failure` | Why it could not start; absent once it does |
| `onlyProviderOf` | Required component kinds only it provides, such as `display runtime` |
