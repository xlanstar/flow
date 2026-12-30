# Settings

> Flow's settings file and key bindings, where files are stored, how to reset them, and the playback properties that are not saved.

## settings.json

Settings live in `~/.config/flow/settings.json`. Edit the file or use the [settings window](#settings-window); a saved change applies at once, without reopening Flow. Without the file, every setting has its default.

```jsonc
// ~/.config/flow/settings.json
{
    "audio.volume": 60,     // volume when a file opens
    "playback.rate": 1.25,
    "mcp.enabled": true,    // turn on the MCP server
}
```

- **Format**: JSON in UTF-8, plus `//` and `/* */` comments and trailing commas. Keys are Property names on a single level. Values are numbers, Booleans, strings, string arrays, or object arrays.
- **Keys** (behavior is described in [`properties.md`](properties.md#list)):

    | Key | Type | Default | Description |
    | --- | --- | --- | --- |
    | `audio.volume` | number | `100` | Volume in percent, 0 to 100 |
    | `audio.mute` | Boolean | `false` | Mute |
    | `audio.normalize` | Boolean | `false` | [Loudness normalization](properties.md#audio) |
    | `audio.passthrough` | Boolean | `false` | [Audio passthrough](properties.md#audio); not in the settings window |
    | `playback.rate` | number | `1` | Playback speed, 0.25 to 4 |
    | `video.rotate` | integer | `0` | Clockwise rotation, a multiple of 90 |
    | `video.brightness` | integer | `0` | Brightness, -100 to 100 |
    | `video.contrast` | integer | `0` | Contrast, -100 to 100 |
    | `video.saturation` | integer | `0` | Saturation, -100 to 100 |
    | `video.gamma` | integer | `0` | Gamma, -100 to 100 |
    | `video.sync` | string | `"display-resample"` | [Video sync](properties.md#video): `display-resample` or `audio` |
    | `render.scale` | string | `"bilinear"` | [Scaler](properties.md#rendering): `auto`, `bilinear`, or an id of `render.scalers` |
    | `render.scale-light` | string | `"auto"` | [Scaling light](properties.md#rendering): `auto`, `linear`, `sigmoid`, or `gamma` |
    | `render.sharpen` | integer | `0` | Sharpen strength, 0 (off) to 100 |
    | `render.dither` | string | `"auto"` | [Dither](properties.md#rendering): `auto`, `no`, `ordered`, or an id of `render.ditherers` |
    | `render.tonemap` | string | `"auto"` | [HDR tone mapping](properties.md#rendering): `auto`, `system`, `bt2390`, or an id of `render.tonemappers` |
    | `render.frame-nodes` | object array | `[]` | Frame Graph [nodes](properties.md#rendering), each `{"type": ..., "bypass": false, ...parameters}`, where `type` is an id of `render.node-types` |
    | `render.display-nodes` | object array | `[]` | Display Graph nodes in the same form. A user shader is `{"type": "user-shader.<file name>", "bypass": false, ...//!PARAM values}`, such as `"user-shader.FSRCNNX_x2_8-0-4-1.glsl"`, with its file in the [module's folder](#locations) |
    | `sub.scale` | number | `1` | Subtitle size factor, 0.1 to 10 |
    | `sub.pos` | integer | `100` | Subtitle position, 0 (top of the picture) to 100 (as authored) |
    | `window.keep-aspect` | Boolean | `false` | [Lock the window](properties.md#window) to the video's aspect ratio |
    | `window.statistics` | Boolean | `false` | Show the statistics OSD |
    | `window.thumbnails` | Boolean | `true` | Show thumbnails on the seek bar |
    | `mcp.enabled` | Boolean | `false` | Turn on the [MCP server](mcp.md#enable) |
    | `mcp.port` | integer | `17996` | Port of the MCP server, 1 to 65535 |
    | `modules.disabled` | string array | `[]` | Ids of [disabled modules](properties.md#modules), such as `"dev.lanstar.flow.libass"` |
    | `vapoursynth.path` | string | `""` | VapourSynth's `libvsscript.dylib`; empty finds the Homebrew install. See [VapourSynth](architecture/modules.md#vapoursynth) |

    Third-party modules may add keys, which start with the module's id.

- **Precedence**: a setting is the starting value of its Property. A value changed from the control bar, a shortcut, or MCP wins until that key changes in `settings.json`, and is never written back.
- **Out-of-range values**: speed, volume, color, sharpen, and subtitle values are clamped. An `mcp.port` outside 1 to 65535 and a `video.rotate` that is not a multiple of 90 are invalid.
- **Errors**: Flow lists the problems in an alert.
    - With a syntax error (shown with line and column) or an unreadable file, the previous settings stay in effect.
    - An unknown key, a Property that cannot be saved (such as `playback.paused`), or an invalid value skips only that key.
    - An invalid node parameter takes its default; the rest of the list applies.
- **Old keys**: at launch, before reading the file, Flow moves `render.user-shaders` and `render.user-shader-opts` into `render.display-nodes` and removes both keys. Each shader becomes an entry after the existing ones, with the options its `//!PARAM`s take. If the file cannot be read, parsed, or written, it stays unchanged and Flow tries again at the next launch.

## Settings window

`Flow > Settings...` (⌘,) edits `settings.json` and `input.conf`. As in System Settings, a sidebar switches between pages:

| Group | Page | Contents |
| --- | --- | --- |
| Player | General | Starting playback speed, [language](#language), location of `settings.json` |
| Player | Interface | Keep the video's aspect ratio, statistics OSD, seek bar thumbnails; reset the control bar's position |
| Media | Video | Rotation, color, scaler, scaling light, sharpen, HDR tone mapping, dither, video sync |
| Media | Processing | Preprocessing (`render.frame-nodes`), Postprocessing (`render.display-nodes`, user shaders included), and Pipeline, what runs on the current video |
| Media | Audio | Volume, mute, loudness normalization |
| Media | Subtitles | Size and position |
| Control | Shortcuts | [`input.conf`](#inputconf) |
| Control | MCP | Turn on the [MCP server](mcp.md) and set its port |
| Extensions | Modules | Turn modules on and off (`modules.disabled`); install, update, and uninstall third-party modules; modules' own settings. Pages that modules add follow it |

**Search**: the field above the sidebar finds pages and settings by title (in the app's language or English) or `settings.json` key (`video.brightness`). It also finds shortcuts by command title or whole key (`⌘F`, `SPACE`), and modules by name. The sidebar lists only the matching pages, with the matching settings under each.

**How edits are written**

- A change is written and applied at once. Only that key's value changes, or a new key goes after the last one; your comments and order stay. Changes just saved by another editor are kept.
- In the node lists only the edited parameter changes. A comment moves with the item below it or on the same line, and stays when the item is removed.
- If `settings.json` is a symbolic link, the file it points to is written.
- Sliders write 0.3 seconds after they stop. A slider off its default shows a reset button; click it or double-click the slider to reset.
- Saving in another editor updates the window. Problems show at the top of the page that edits the file. A `settings.json` with a syntax error, or an `input.conf` that cannot be read, cannot be edited here; fix the file first.

**Video page**: the Scaler, HDR Tone Mapping, and Dither menus list the built-in choices and those modules offer. A choice in `settings.json` that no module offers now, such as one of a disabled module, stays listed.

**Processing page**: shown only while a module offers node types or a list has entries. Preprocessing nodes process each decoded frame in list order before it is shown. Postprocessing nodes run while the picture is drawn, ordered by their hook, then by list order within a hook.

- **Add, remove, reorder**: the + menu lists node types by module; the same type can be added more than once. The - button or Delete removes the selected row. Reorder by dragging, or with Move Up and Move Down in the context menu or VoiceOver.
- **Turn off**: the row's checkbox writes `bypass`; the node keeps its place and parameters.
- **Parameters**: select a row (click it, or press Space or Return) to show its parameters. Numbers are sliders, or fields when they have no limits; a field is written on Return or when you leave it. A file parameter lists imported files; use Import... or drop a file on the row to import one into the [module's folder](#locations). Changes show at once, also while paused.
- **Row details**: the module and, in Postprocessing, the hooks (a user shader's `//!HOOK`s). During playback also the time per frame (that of the node's segment in Preprocessing, the GPU time of its passes in Postprocessing) and the output frame rate if the node changes it.
- **Nodes with no effect**: playback goes on, and the row says why:
    - the node could not be created (script error, shader compile error);
    - it was too slow and is bypassed. A Postprocessing node is tried again by itself after a while, or at once after its settings change (see [Compilation](architecture/rendering.md#compilation));
    - none of its steps changes the picture with the current video, window size, and settings, such as an upscaler with nothing to enlarge.
- **Unavailable types**: an entry whose module is disabled or missing stays in the list under its type id and can be removed.
- **Invalid list**: if an entry is not a node, such as one without `type`, the whole list is invalid and cannot be edited here; fix the file first.
- **User shaders**: Import..., or drop `.glsl` or `.metal` files on Postprocessing, to copy them to the module's folder, replacing files of the same name, and add them to the list. User Shaders under the list shows the imported files: + adds another entry, and the trash button deletes the file and all its entries after you confirm. Removing an entry keeps the file. Show in Finder opens the folder.
- Files can be imported only here. MCP, the CLI, and `flow://` can only name imported ones.
- **Pipeline**: read-only. It lists the Frame Graph's segments (nodes, runtime, time per frame, output frame rate, or why bypassed), skipped entries, and the nodes at each Display Graph hook with their pass and GPU time or why they are skipped. A node that shares a pass with built-in steps shows the whole pass's time. It updates every second, only while the page shows.

**Shortcuts page**: lists all shortcuts and marks those `input.conf` changed, added, or removed. Add, edit, or remove shortcuts, or restore the default. Keys and commands are written as in `input.conf`; wrong arguments show the command's usage. An edit replaces only the command on that key's line, a new shortcut goes at the end of the file, removing a default key writes `KEY ignore`, and restoring the default deletes the key's lines.

**Modules page**: one list, by name, of the installed modules and the reviewed [Community Modules](architecture/modules.md#community-modules). Third-party modules show their version, origin (a link to the GitHub repository, or `File`), summary, and place in the preference order unless it is last.

- **Turning a module off or on** applies at once: the video that is playing switches to other modules, or back. Features no other module provides, such as subtitles, stop. A module that is the only provider of a required part, such as the display, cannot be turned off; the reason is shown under its name, as it is for a module that failed to start.
- **Search** matches names, ids, summaries, and repositories. **Filter** shows only Installed or Not Installed modules; Hide Built-in Modules is on by default. Both reset each time the page opens.
- **Add**: Choose File... or Install from GitHub... (a repository, a release, a module's folder, or a `.flowmodule` download). You can also drop a `.flowmodule` on the page, open it in Finder, or drop it on the Dock icon. Install on the [website's list](https://flow.lanstar.dev/modules) opens Flow and asks here.
- **Before installing**, Flow shows the version, source, required capabilities, formats, and order to confirm. Modules are not signed and run with Flow's permissions, so install only modules you trust. See [Installation](architecture/modules.md#installation).
- **More menu**: Show Data in Finder, or Uninstall... The module stops at once and is removed when Flow restarts; its data stays.
- **Check for Updates** covers modules installed from GitHub or Community Modules. An update shows as `Update to <version>` and is confirmed like an install.
- **Restart**: if a removed or updated module needs one, a Restart button at the top reopens Flow.
- Community Modules are fetched each time the page opens. If that fails, the last copy is used; without one, the list shows why, with Try Again.

## input.conf

Custom shortcuts live in `~/.config/flow/input.conf`, in mpv's format: a key and a command per line. They override the [default shortcuts](getting-started.md#keyboard-shortcuts), and menus and control bar hints follow as soon as you save. The Shortcuts page of the [settings window](#settings-window) edits the same file.

```sh
# ~/.config/flow/input.conf
RIGHT    seek 10                  # instead of the default 5 seconds
Meta+r   cycle video.rotate       # new: ⌘R rotates
Meta+j   set sub.track no         # new: ⌘J turns subtitles off
m        ignore                   # remove the default M
```

- **Keys**: modifiers `Ctrl+`, `Alt+`, `Shift+`, and `Meta+` (⌘) come first. Special keys have names such as `SPACE`, `ENTER`, and `LEFT`; any other key is one character, case-sensitive (`M` is Shift+M). For the full rules see [Key bindings](architecture/player-api.md#key-bindings).
- **Commands**: `seek`, `set`, `add`, `cycle`, `play`, `pause`, `stop`, `frame-step`, `playlist-prev`, `playlist-next`, and those modules register, with the arguments in [Key bindings](architecture/player-api.md#key-bindings). `ignore` removes the key's default binding.
- **Quotes**: quote an argument that has spaces or starts with `#`, with double quotes (`"a b"`, with escapes such as `\"` and `\\`) or single quotes (taken literally), as in mpv. Outside quotes, a word starting with `#` begins a comment.
- **Errors**: Flow lists the numbers of the lines it cannot parse in an alert; the other lines apply.

## Language

Flow follows the system's preferred languages. It is available in English, Traditional Chinese, Simplified Chinese, Japanese, Korean, German, French, and Spanish, and uses English for any other. To change only Flow's language, add Flow under System Settings > General > Language & Region > Applications (the button on the General page opens it), or run:

```sh
defaults write dev.lanstar.flow AppleLanguages '(zh-Hant)'   # Traditional Chinese; others: zh-Hans, ja, ko, de, fr, es, en
defaults delete dev.lanstar.flow AppleLanguages              # follow the system
```

MCP output, logs, and the names of Properties and Commands are not translated (see [Localization](architecture/player-api.md#localization)).

## Playback history

Flow remembers where each file stopped and the adjustments made while it played. Opening the file again resumes there with those adjustments, without asking, like mpv's `save-position-on-quit` and IINA.

- **Resuming**: files resume however you open them in the app (drag and drop, the `File` menu, Finder, recent files, ⌘← and ⌘→) and with `flow` without `--start`. MCP's `load` starts from the beginning. So does a file that played to the end, stopped within the first 5 seconds, or stopped within the last 5% (at least 10 seconds).
- **Adjustments**: speed, volume, mute, rotation, brightness, contrast, saturation, gamma, and subtitle size and position are remembered per file. Setting one back to its value in `settings.json`, or to the default, forgets it. When the file opens again, by any means including MCP, remembered values override `settings.json` and what the previous file left; the rest carries over from the previous file. Other values, such as the scaler, subtitle delay, and subtitle track, are not remembered.
- **When it saves**: on pause, on seek, at the end, on opening another file, on quitting, and every 30 seconds during playback. Writing happens in the background and does not affect playback.
- **Identity**: a file is known by its path, a network source by its URL. A file that is moved or renamed counts as new.
- **Recent files**: the welcome window lists the 20 files played last. Removing one also forgets its position and adjustments; clearing the list forgets those of every file.

## Locations

| Path | Contents |
| --- | --- |
| `~/.config/flow/` | `settings.json` and `input.conf`; Flow makes the folder at launch |
| `~/Library/Application Support/dev.lanstar.flow/` | [Playback history](#playback-history) (`Library.store`), made when the first file is opened |
| `~/Library/Application Support/dev.lanstar.flow/Modules/` | Modules' files, such as imported scripts: a folder per module, named by its id, made on first use. User shaders are in `dev.lanstar.flow.user-shaders/` |
| `~/Library/Application Support/dev.lanstar.flow/Installed Modules/` | Installed third-party modules: a folder per module, named by its id, with `receipt.json` and the bundle of each version. `.staging/` holds installs in progress; `.loading` and `.launches/` record what was loading, so Flow can recover from a crash. See [Recovery](architecture/modules.md#recovery) and [Installation](architecture/modules.md#installation) |
| `~/Library/Caches/dev.lanstar.flow/UserShaders/` | Compiled user shaders; safe to delete |
| `~/Library/Caches/dev.lanstar.flow/community-modules` | Copy of the [Community Modules](architecture/modules.md#community-modules) list; safe to delete |
| `~/Library/Preferences/dev.lanstar.flow.plist` | Control bar position and language |
| `~/Library/Saved Application State/dev.lanstar.flow.savedState` | Window state saved by macOS |

## Reset

Delete `settings.json` and `input.conf` to return to the defaults. To delete all settings, playback history, modules, and window state, quit Flow and run:

```sh
rm -rf ~/.config/flow
rm -rf ~/Library/Application\ Support/dev.lanstar.flow   # playback history, modules' files, and installed modules
defaults delete dev.lanstar.flow
rm -rf ~/Library/Saved\ Application\ State/dev.lanstar.flow.savedState
```

To remove the app too, see [`installation.md`](installation.md#uninstall).

## Playback properties

The control bar, the adjustments panel, shortcuts, and [MCP](mcp.md) change these without writing settings. They stay when another file opens and return to `settings.json` or the default when Flow quits; some are also [remembered per file](#playback-history). For their behavior see [`properties.md`](properties.md).

| Item | Default | Range | Where |
| --- | --- | --- | --- |
| Volume | 100% | 0 to 100% | Control bar, ↑ ↓, MCP `audio.volume` |
| Mute | Off | | Control bar, M, MCP `audio.mute` |
| Loudness normalization | Off | | MCP `audio.normalize` |
| Playback speed | 1x | 0.25x to 4x; 0.5x to 2x from the control bar and shortcuts | Control bar, [ ], MCP `playback.rate` |
| Rotation | 0° | Multiples of 90°, clockwise | Adjustments panel, ⌘K, MCP `video.rotate` |
| Brightness, contrast, saturation, gamma | 0 | -100 to 100 | Adjustments panel, 1 to 8, MCP `video.brightness`, `video.contrast`, `video.saturation`, `video.gamma` |
| Scaler | Bilinear | Automatic, Bilinear, or one of `render.scalers` | Adjustments panel, MCP `render.scale` |
| Scaling light | Automatic | Automatic, Linear, Sigmoid, Gamma; unavailable with Bilinear | Adjustments panel, MCP `render.scale-light` |
| Sharpen | 0 (off) | 0 to 100 | Adjustments panel, MCP `render.sharpen` |
| Dither | Automatic | Automatic, Off, Ordered, or one of `render.ditherers` | MCP `render.dither` |
| HDR tone mapping | Automatic | Automatic, System, BT.2390, or one of `render.tonemappers` | MCP `render.tonemap` |
| Subtitle track | The track in a preferred language, else the one flagged as default | Off or a track of the file; chosen again for each file | Adjustments panel, `Subtitles` menu, J ⇧J, MCP `sub.track` |
| Subtitle delay | 0 s | -3600 to 3600 s; negative is earlier | Adjustments panel, `Subtitles` menu, Z ⇧Z, MCP `sub.delay` |
| Subtitle size | 1x | 0.1x to 10x; 0.5x to 2x in the adjustments panel | Adjustments panel, `Subtitles` menu, ⇧F ⇧G, MCP `sub.scale` |
| Subtitle position | 100 (as authored) | 0 (top of the picture) to 100 | Adjustments panel, `Subtitles` menu, R ⇧R, MCP `sub.pos` |

For all shortcuts see [`getting-started.md`](getting-started.md#keyboard-shortcuts).
