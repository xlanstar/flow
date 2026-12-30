# Player API

> `PlayerAPI`, the player's only public interface, and the platform integration built on it. Overview: [`architecture.md`](../architecture.md).

## Commands and properties

The UI, automation, and modules all drive the player through the same Commands and Properties, modeled on mpv, so a module can do anything the built-in UI can. `FlowPlayerAPI` defines `PlayerAPI`; `PlayerController` in `FlowController` implements it. `FlowEngine` sees only `PlayerBackend`, which is `PlayerAPI` plus what an engine needs: registering Command handlers, publishing read-only Properties, emitting Events, and providing statistics and thumbnails.

```swift
@MainActor
public protocol PlayerAPI: AnyObject {
    var properties: [PropertyDescriptor] { get }    // the catalog; observable
    func value<Value>(of key: PropertyKey<Value>) -> Value
    /// Throws for unregistered or read-only properties and invalid values; stores the normalized (e.g. clamped) value.
    func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError)
    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken
    // By name; nil while not registered.
    func value(ofProperty name: String) -> PropertyValue?
    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken
    func set(property name: String, to value: PropertyValue) throws(PropertyError)
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws
    var commands: [CommandDescriptor] { get }            // commands with a text form; observable
    func execute(_ command: InputCommand) async throws   // text form, see Key bindings
    func execute(line: String) async throws              // one command line (extension)
    var bindings: [InputBinding] { get }                 // observable
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken
    var statistics: PlayerStatistics { get }             // pulled on each read
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail?
}
```

**Properties** are named, typed, and observable. `value(of:)` takes part in Observation tracking, so SwiftUI updates directly. See [`properties.md`](../properties.md) for the list and behavior.

- **Catalog**: each Property is registered with a `PropertyDescriptor`: name, value type, default, read-only, savable, `cycle` steps or choices, normalization, and a summary for automation. The rules always come from the registered descriptor; a `PropertyKey` is only a typed name. Built-in Properties are the ones the core reads or writes. Their defaults, steps, and normalization are player policy, so they live in `FlowController` (`BuiltinProperties.swift`), not in the contract.
- **Owners**: every other Property, Command, and default key binding belongs to an owner that registers it at runtime through `VocabularyRegistry`; revoking the owner removes them all. A duplicate name throws `RegistrationError.duplicate`, registering after revocation `.revoked`.
    - The frontend passes a `FrontendVocabulary` with what the core never reads: `window.fullscreen`, `window.keep-aspect`, `window.statistics`, and `mcp.*`. Commands whose handler needs the app are registered through `FlowPlayer.makeVocabulary(owner:)`.
    - `playlist-prev` and `playlist-next` are such Commands (as in mpv). They open the previous or next media file in the folder of `playback.path`, in Finder's name order, skipping hidden files, and resume it from the playback history. They do nothing past the first or last file, or for a network URL.
    - Modules register through `ModuleContext.vocabulary` (see [Module API](modules.md#module-api)).
- **Not registered**: a typed read returns the type's `placeholder` (`false`, `0`, empty, `nil`, or the first choice) and never traps. An observer may be added before registration and survives revocation. The same name with another value type counts as not registered.
- **Choices**: a `PropertyType.choice` value is one of a fixed set of strings; in Swift, a `PropertyChoice` enum.
- **Objects**: a `PropertyType.object` value is an ordered `PropertyObject`, a JSON object in `settings.json` and MCP. Normalization may replace only the invalid parts with defaults; `PropertyDescriptor.invalidParts(of:)` names those parts so settings can report them.
- **By name**: `value(ofProperty:)` and `set(property:to:)` decode a `PropertyValue` and then follow the same rules as the typed API. MCP builds its `set` schema and `status` from the catalog.
- **Read-only**: only the engine (`PlayerBackend.publish`) and a Property's owner (`VocabularyRegistry.publish`) can write one. Frontends and modules only get `PlayerAPI`.
- **Layers**: the effective value is the highest layer set: `default < user settings < per-file overrides < runtime`. `set` and `publish` write the runtime layer. `replaceUserSettings(_:)` and `replaceFileOverrides(_:)` replace a whole layer and accept only savable Properties.
    - A Property whose user setting changes loses its runtime value, so an edited setting applies at once.
    - A Property in the new per-file overrides loses its runtime value too, so what a file remembers wins over adjustments left from the previous file. Other adjustments carry over to the next file.
    - A savable Property registered after the files were read starts with its value from them.

**Commands** are named, have typed arguments, and may be asynchronous: `load`, `seek`, `play`, `pause`, `stop`, `frame-step`, `set`, `add`, and `cycle`.

- **`load`** behaves the same for the UI, MCP, and modules:
    - With media open, it first opens the new source and container. If that fails it throws `PlayerError` and the current media plays on: no Property changes and no Event is sent.
    - Only then does it unload the current media, write `LoadRequest.paused` (default `false`) to `playback.paused`, and enter `loading`. A new file therefore always plays unless asked not to; pausing while it loads stops at the first frame.
    - Without media it enters `loading` right away. Any failure from then on enters `error`.
    - `LoadRequest.start` (mpv `start`) starts there with an exact seek, clamped to the media. The first frame shown is the one at that position, `playback.position` already holds it at `fileLoaded`, and no `seek` Event is sent.
- **`seek`** takes an absolute or relative target and a `SeekMode`. A relative target adds to the target of the seek in progress, so repeated key presses add up (see [State machine and seeking](engine.md#state-machine-and-seeking)).
- **`frame-step`** pauses and shows the next or previous frame (see [Frame stepping](engine.md#frame-stepping)).
- **`set`, `add`, `cycle`** work on any writable Property, as in mpv, and need no engine. Results are normalized like any other write.
    - `set` decodes text by the Property's type: `yes`/`no` or `true`/`false` for Bool, numbers, strings, and choices as they are. `no` or `null` sets an optional Property to `nil`, e.g. to turn `sub.track` off. Arrays and objects have no text form and throw `PropertyError.notText`.
    - `add` applies to integer and floating-point Properties.
    - `cycle` toggles a Bool or moves to the next value, `up` or `down`: a track selector goes through off and each track of its kind, a choice through its values and any ids modules offer (e.g. `render.scale`). Both wrap around. Steps (`playback.rate`) stop at the ends unless the descriptor wraps (`video.rotate`).

**Events**: `fileLoaded`, `seek`, `playbackRestart` (the first frame after a load or seek is on screen), `trackSwitched` (a `sub.track` change took effect, see [Track selection](subtitles.md#track-selection)), and `endFile` (end of file, stopped, or error). A forward `frame-step` is not a seek, so it sends neither `seek` nor `playbackRestart`.

**Order**: Properties change before the Event that reports them is sent, so a handler already reads the new values. `playback.error` is written before `playback.state` becomes `error`. Property observers run synchronously on the write, hence before the Event.

**Thumbnails**: `thumbnail(at:maxSize:)` returns a seek bar preview from a pipeline of its own (see [Thumbnails](engine.md#thumbnails)).

### Key bindings

Key bindings are data, not UI code: one key and one command line per line, in the format of mpv's `input.conf`, e.g. `SPACE cycle playback.paused` or `RIGHT seek 5`.

- **Order**: built-in defaults (`InputConf.defaults`), then each owner's in the order the owners were made, then the user's `input.conf`. A later binding for the same key replaces the earlier one in place, a new key goes last, and `KEY ignore` in `input.conf` removes a key. The default keys are listed in [`getting-started.md`](../getting-started.md#keyboard-shortcuts).
- **User file**: `~/.config/flow/input.conf` (see [`settings.md`](../settings.md#inputconf)) is read and watched together with `settings.json`. Lines that do not parse are reported as `SettingsIssue.invalidBindings`; the others apply.
- **`PlayerAPI.bindings`** is the merged result. Menus, shortcuts, and tooltips such as "Play (Space)" are made from it and follow edits to the file. A frontend only turns a binding into a platform shortcut and menu item; the action is always the binding's command.
- **Keys** (`KeyChord`) have platform-neutral names. The modifiers `Ctrl+`, `Alt+`, `Shift+`, and `Meta+` (⌘ on macOS) come first. Named keys are `SPACE`, `ENTER`, `ESC`, `TAB`, `BS`, `DEL`, `LEFT`, `RIGHT`, `UP`, `DOWN`, `HOME`, `END`, `PGUP`, and `PGDWN`; names and modifiers ignore case. Any other key is a single character, where case matters: `M` is Shift+M.
- **Comments and quotes** follow mpv. An unquoted word starting with `#` begins a comment. A word with spaces, or starting with `#`, goes in double quotes (`"a b"`, with the escapes `\"`, `\\`, `\n`, `\r`, and `\t`) or single quotes (taken literally). A closing quote must be followed by whitespace or the end of the line. Backslashes and quotes inside an unquoted word are literal. A line with an unclosed quote or an unknown escape does not parse. The key itself is never quoted.
- **Commands** (`InputCommand`) are a name and words separated by spaces. `PlayerAPI.execute(_:)` parses them with the `CommandDescriptor` of that name and throws `CommandError.unknownCommand` or `.invalidArguments`. Key bindings, `flow -c`, and the MCP `command` tool all run through it and report failures with `failureMessage(for:)`, one stable English line. `CommandDescriptor.usage` and `.summary` supply the help text of the MCP `command` tool and the shortcut editor.

Built-in commands with a text form (`load` has none):

| Command | Notes |
| --- | --- |
| `seek <seconds> [relative\|absolute] [exact\|keyframe]` | Default `relative` and `exact` |
| `set <property> <value>` | Value syntax: `set` in [Commands and properties](#commands-and-properties) |
| `add <property> [<amount>]` | Default 1 |
| `cycle <property> [up\|down]` | Default `up` |
| `frame-step [<frames>]` | 1 (default), or -1 for the previous frame |
| `play`, `pause`, `stop` | |

### Settings

`SettingsFile` in `FlowSettings` reads `settings.json` (format: [`settings.md`](../settings.md#settingsjson)) and `input.conf` from `~/.config/flow`. It writes to the player only through `SettingsSink`, which can replace the user settings layer and the user's bindings and nothing else. Frontends see it as `UserSettings` in `FlowSettingsAPI`, a contract modules do not see. `FlowPlayer` starts it before activating modules (see [Enabling and disabling](modules.md#enabling-and-disabling)) and exposes it as `FlowPlayer.settings`; players made for Benchmarks read no user settings.

- **Reading**: the first read is synchronous on the main actor, so the first file already plays with the settings. A `DispatchSource` then watches the folder (rename, create, delete) and the files (in-place writes). 50 ms after events settle, the files are read on a background queue and applied on the main actor. Unchanged content does nothing. A read that may predate one of Flow's own writes is dropped and repeated.
- **Writing**: `set(setting:to:)` normalizes the value, reads the file again, and replaces only that key's value (its last occurrence if repeated), or adds the key after the last member. Comments, order, and all other text stay. Symbolic links are resolved first, then the target is replaced atomically. A file with a syntax error, or one that cannot be read, throws `SettingsError.fileHasErrors` and is not written.
- **Lists**: `update(list:_:)` edits `render.frame-nodes` and `render.display-nodes`. The caller gets the entries the file holds now, as written, and returns which to keep, change, or add; kept entries retain their text and comments. If the file's list is invalid it throws `.invalidValue` and writes nothing.
- **Bindings**: `bind(_:to:)` replaces the command of the key's last line in `input.conf`, or adds a line at the end; `resetBinding(_:)` removes all lines for the key. Lines that do not parse stay. A binding the file cannot hold, such as the key `#`, throws `.invalidBinding`. `defaultBindings` are the bindings below `input.conf`; comparing them with `PlayerAPI.bindings` shows what the file changed.
- **Issues**: `UserSettings.issues` lists syntax errors (line, column, English detail), files that cannot be read (including invalid UTF-8), unknown keys, Properties that are not savable, invalid values or parts of values, and binding lines that do not parse. A syntax error or unreadable file keeps the previous settings; any other issue skips only that key, part, or line. The app shows an alert when the issues change.

### Errors

Loading and playback failures are `PlayerError`s with three parts:

| Part | Purpose |
| --- | --- |
| `code` | Stable, e.g. `cannotOpen`, `unsupportedFormat`, `decodeFailed`; also picks the localized sentence for users (`localizedDescription`) |
| `detail` | English: the components that failed and why, for logs and bug reports; never translated |
| `failureReason` | The system's reason in the app's language, when known, e.g. a network source's `URLError` or HTTP status, including an HLS segment's. The app's alert shows it on a second line |

- A demuxer that fails because of a source error with a `failureReason` makes the load fail with `cannotOpen`, not `unsupportedFormat`: the format is not the problem.
- Commands throw `PlayerError`. A `load` replaced by a newer `load` or `stop` throws `CancellationError`.
- Without media, `play`, `pause`, `seek`, `frame-step`, `playlist-prev`, and `playlist-next` throw `notLoaded`.
- `seek` and a backward `frame-step` throw `notSeekable` when `playback.seekable` is `false`; playback goes on.
- `frame-step` only pauses, without an error, while a seek is in progress, when stepping forward from `ended`, and in media without video.
- `FlowPlayer.attach(_:)` throws `displayFailed` if no presenter and display runtime can show the view, and `shutDown` after `shutdown()`.
- A playback failure writes `playback.error`, then `playback.state`, then sends `endFile(.error)`. The next `load` or `stop` clears it.

### Statistics

`PlayerAPI.statistics` returns `PlayerStatistics`, the one source for the statistics OSD, the Processing page of the settings window, the MCP `statistics` tool, and Benchmarks. Totals only grow, so subtract two reads for an interval.

It is pulled, not published. Counters change every frame; as a Property or Event they would cost main-actor writes and notifications even with nobody looking. A read collects atomic counters from the engine, and the reader picks the rate.

| Field | Content |
| --- | --- |
| `playback` | Frames rendered, dropped, hidden (consumed while [vsync is stopped](rendering.md#idle-and-stalls)), overflowed, presented, and [late](engine.md#clock-and-av-sync); audio underruns and overflow; presentation latency |
| `sync` | The mode in effect, which is `display-resample` only while the display drives the clock; measured video and audio speed; refreshes per frame (e.g. 5 or 2.5); times the refresh grid was rebuilt (see [Clock and A/V sync](engine.md#clock-and-av-sync)) |
| `display` | The display runtime's `DisplayCounters`: frames submitted and skipped, passes, GPU time and errors, decoded surfaces, zero-copy mismatches (see [Runtime interface](rendering.md#runtime-interface)). `nil` until a presenter is attached; restarts from 0 when paired again |
| `planPassCount`, `planRedrawPassCount` | Passes of the current `DisplayPlan`, and passes redrawn when only the overlay changes (0 if it redraws all). `display.lastPassCount` must equal the one that applies (see [Pass count](../benchmark.md#pass-count)) |
| `components` | Implementations chosen for the current media, including the subtitle decoder and renderer; `nil` where there is none |
| `video` | Format negotiation: the source `VideoFormat`, the decoder's pixel format and whether it is its native layout, and the plan's output size, format, colors, and tone mapper. `nil` without video |
| `frameSegments`, `prereadFrames` | The Frame Graph's segments with output frame rate, frame count, time, and bypass reason, and the frames waiting ahead of the display. Segment counts restart with each file and when `render.frame-nodes` changes |
| `nodes` | Where each node runs, or why it is skipped or bypassed: `render.frame-nodes` entries, then the current Display Graph nodes, then `render.display-nodes` entries that made no node. The last are listed even without video, so an editor can show, for example, a shader that does not compile |

- GPU times cover only the frames in `gpuFrames`, not every submitted frame. A reader that polls at least every 2 seconds gets every frame measured; otherwise they are a sample (see [DisplayRuntime](rendering.md#displayruntime)). A node's GPU time is its pass's; `sharesPass` marks a pass that also runs built-in steps.
- `FlowPlayerAPI` does not depend on `FlowModuleAPI`, so pixel formats appear by name.

## Platform integration

| Target | Implementation |
| --- | --- |
| SwiftUI | `FlowUI`'s `PlayerModel` projects Properties and turns UI actions into Commands and Property writes. Media is open when `playback.path` is not `nil` |
| Shortcuts and menus | `PlayerCommands` turns `PlayerAPI.bindings` into menu items with key equivalents (see below) |
| Settings window | `SettingsView`, an editor of `settings.json` and `input.conf` in the app's `Settings` scene (⌘,) |
| Now Playing, media keys | `NowPlaying` in `FlowUI`, over `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` |
| Playback history | `PlaybackHistory` in `FlowLibrary`, stored with SwiftData |
| Welcome window | `WelcomeView` in `FlowUI`, shown by the player window while no media is open |
| About | `AboutView` in `FlowUI`, opened from Flow > About Flow: version, copyright, `LICENSE`, `THIRD_PARTY_NOTICES.md`, a link to the release with the LGPL libraries' source, and a button for the license folder |
| AI agents | `FlowMCP` wraps Commands and Properties as MCP tools (see [`mcp.md`](../mcp.md)) |
| Command line | `flow`, at `Contents/Helpers/flow` in the app (see [`cli.md`](../cli.md)) |
| Modules | `ModuleContext.player`; their own vocabulary through `ModuleContext.vocabulary` |

- **Window**: a single window that shows the welcome window without media and resizes to the video when a file opens. `window.keep-aspect` locks it to the video's aspect ratio; otherwise the picture is centered with black bars. Full screen is native.
- **Opening files**: ⌘O, drag and drop (files, or links whose scheme is in `playback.schemes`), Finder's Open With, `flow`, and `flow://open` links. App Sandbox is off.
- **Opening URLs**: File > Open URL… (⇧⌘O) or the welcome window's button. It takes only URLs whose scheme is in `playback.schemes` and, except for `file`, that have a host; otherwise Open is disabled and the accepted prefixes are listed.
- **Seek bar**: dragging sends `.keyframe` seeks, releasing one `.exact` seek. Hovering shows the time and, with `window.thumbnails`, a thumbnail; it is an IOSurface set as layer contents, so it is never copied.
- **Menus**: bindings that change `window.*` are in View and always available. `video.*` goes to Video, `sub.*` to Subtitles after the track picker, everything else to Playback; these need open media. A Modules menu appears while a module registers one. Disabled items drop their key equivalent, because a disabled item still swallows its key, and arrow keys and Return belong to the welcome window's list.
- **Subtitle track picker**: Off and each subtitle track, named by language and title ("Track N" without either; tracks with the same name get their number). Disabled without video or subtitle tracks.
- **Adjustments panel**: the last button of the control bar opens it over the video at the trailing edge; the controls stay visible while it is open. It sets rotation, color adjustments, `render.scale`, `render.scale-light`, `render.sharpen` (when registered), and `sub.*` directly, and offers a reset for each value that differs from its default.
- **Settings window**: the sidebar groups the pages General, Interface, Video, Processing (only while modules offer node types or file lists, or the settings hold nodes), Audio, Subtitles, Shortcuts, MCP, Modules, and one per module that registers a page. Its search matches setting names and keys. It reads and writes only through `UserSettings`; `PlayerAPI` is used for what the files cannot tell, such as `modules.list`. The one exception is resetting the control bar position, which is in the app's defaults. Sliders write 0.3 seconds after they stop, other controls at once. Editing `settings.json` is disabled while it has a syntax error or cannot be read. The Modules page also installs external modules (see [Installation](modules.md#installation)).
- **Now Playing**: shows title, duration, position, rate, and state. It updates on state changes and seeks, never on `playback.position` while playing, since the system extrapolates from the rate (PERF-04). A seek during playback stays "playing" and updates once, on arrival: showing "paused" in between keeps MediaRemoteUIService and WindowServer busy for seconds and delays the frames after the seek. Remote commands map to `play`, `pause`, and `seek` (skips are 10 seconds) and are disabled without media; skip and position also need `playback.seekable`. Neither center is touched before the first media.
- **Playback history**: records each file's position and adjustments (see [Playback history](../settings.md#playback-history)).
    - The store is `~/Library/Application Support/dev.lanstar.flow/Library.store`, named explicitly because apps without App Sandbox share `default.store`. It is created in the background by the first file opened. A `@ModelActor` owns the context, so neither the main actor nor the playback threads do file I/O.
    - The app asks `start(for:)` for `LoadRequest.start` before opening a file.
    - Adjustments to a fixed set of savable, file-related Properties (like mpv's `watch-later-options`) that differ from `settings.json`, or else from the default, are saved as the file's overrides. They are applied when `playback.path` changes, before the pipeline is built. A file opened without `start(for:)`, e.g. by MCP, gets them once its record is read.
    - Writes run in order, and only the latest pending write per file is kept. Position and overrides are written separately, so neither overwrites the other.
- **Command line**: `flow` links only `FlowCLI` and AppKit. It opens files by sending a `flow://open` link to Flow; web pages can trigger such links too, so they carry only opening options. The other link, `flow://install`, only starts an install that the user confirms (see [Installation](modules.md#installation)). `--command` sends one line over a Unix socket in the user's temporary directory, and Flow checks the peer's uid, runs the line with `execute(line:)`, and replies with one line.
- **MCP**: while `mcp.enabled` is on, Streamable HTTP at `http://127.0.0.1:17996/mcp` (`mcp.port`), without SSE streams or sessions. It checks Host and Origin against DNS rebinding. There is no stdio helper; Flow must be running.
- **Licenses**: the build copies `LICENSE`, `THIRD_PARTY_NOTICES.md`, and the libraries' license texts to `Contents/Resources/Licenses/`.

The welcome window is part of the player window rather than a scene of its own, so there is still one window and the video view is attached once at launch.

- **When**: it appears without media, after `applicationDidFinishLaunching`, and while no file is being opened. AppKit delivers files and links to open before that point, so a launch from Finder or `flow` never shows it and it stays off the PERF-02 path. It returns after a failed load or `stop`.
- **Content**: Open…, Open URL…, and the 20 files played last, from the playback history rather than `NSDocumentController`, so files opened by MCP are included. The latest is a button on top, which Return resumes; the others are grouped by day. Each row shows only the file name and one status: time left with progress, not found, or the duration; nothing once watched. There are no thumbnails: each would have to be decoded, and QuickLook cannot read formats such as MKV.
- **Keys**: a click selects a row and a double-click opens it. ↑ and ↓ move the selection, Return opens it, Delete removes the file from the history, and Esc clears the selection. While a row is selected the latest file gives up Return, since key equivalents come before the list.
- **Layout**: rows are in a `LazyVStack`, not a `List`, whose `NSTableView` cells each host a view and keep about 2 MB more memory, also after a file opens.
- **Missing files**: existence is checked on GCD threads, one batch per volume, so an offline network volume blocks only one thread. Missing files are dimmed.
- **Boundary**: `WelcomeView` takes `RecentFile` values and actions and does not depend on `FlowLibrary` (see [Dependency direction](packages.md#dependency-direction)).

### Localization

User-visible text is in String Catalogs (`Localizable.xcstrings`). The development language is English; translations are Traditional Chinese (`zh-Hant`), Simplified Chinese (`zh-Hans`), Japanese (`ja`), Korean (`ko`), German (`de`), French (`fr`), and Spanish (`es`).

- **Location**: each catalog is in the target that uses the text: `FlowPlayerAPI` (`PlayerError` messages), `FlowSettingsAPI` (`SettingsIssue` and `SettingsError` messages), `FlowUI`, `FlowMac`, and modules with a UI of their own (`FlowVapourSynth`, `FlowSVP`). Packages set `defaultLocalization: "en"` and look strings up with `#bundle`.
- **Language**: the first of the system's preferred languages that Flow supports, else English. `-AppleLanguages '(zh-Hant)'` overrides it. Package bundles follow the app bundle, so the app's own catalog must contain a language for it to be used anywhere.
- **Keys**: the English text is the key, and notes for translators go in the catalog's `comment`. A new language must be added to every catalog; `FlowUITests` checks that every string in `FlowUI` is translated into every language.
- **Not translated**: Property and Command names, command usage and summaries, the command lines menus show for custom bindings, logs, `PlayerError.detail`, and component ids and format names (`videotoolbox`, `p010`, `bt2020`). MCP output is always English.
