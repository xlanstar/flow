# Getting started

> Open a video, control playback, and learn the shortcuts.

If Flow isn't installed yet, see [Installation](installation.md).

## Open a video

- Drop a file, or a video link from a web page, on the window.
- `File > Open…` (⌘O)
- `File > Open URL…` (⇧⌘O) for `http`, `https`, `dav`, `davs` and `smb` URLs (see [Supported formats](codecs.md#containers)).
- In Finder, right-click a file and choose `Open With > Flow`.
- In a terminal, run `flow <file|url>` (see [Command line](cli.md)).

Flow has one window; opening a file replaces the one playing. A file you stopped partway [resumes where it stopped](settings.md#playback-history). The window takes the video's size, or shrinks to fit the screen.

With no video open, the welcome window lists recently played files. Click the top one, or press Return, to resume it. The rest are grouped by day with the time left: double-click one to open it, or select it with a click or the arrow keys and press Return. Esc goes back to the top file, and Delete removes the selected one from the list. Right-click a file to show it in Finder, remove it, or clear the list.

To make Flow the default player for a format, select a file in Finder, choose `Get Info`, pick Flow under `Open with`, and click `Change All…`.

## Playback controls

Move the pointer to show the control bar: play/pause, elapsed time, seek bar, duration, mute, volume, speed, and adjustments. During playback it hides, with the pointer, after 2.5 seconds of stillness.

- **Seek**: dragging the seek bar previews keyframes; releasing goes to the exact position. Hovering shows the time and a thumbnail of the nearest keyframe, which you can turn off in Settings.
- **Move the control bar**: drag its background. Flow remembers the position; double-click the background to reset it.
- **On the video**: double-click for full screen, right-click to play or pause, drag to move the window.
- **Speed**: 0.5–2×, without changing the pitch.
- **Volume**: double-click the slider for the default volume.
- **Subtitles**: pick a track, or none, in the `Subtitles` menu. When a file opens, Flow picks the track that matches your system languages, else one flagged as default.
- **System controls**: media keys, Control Center and headphones can play, pause, skip 10 seconds and seek.

The adjustments button opens a panel at the right of the window with rotation, brightness, contrast, saturation, gamma, scaler, scaling light, sharpening, and the subtitle track, delay, size and position. A changed control shows a reset button; double-clicking its slider also resets it. Close the panel with its button or Esc.

Adjustments last until you quit Flow and are not written to the settings. Some, such as color, are also [remembered for the file](settings.md#playback-history).

## Keyboard shortcuts

| Key | Action |
|---|---|
| Space | Play/pause |
| ← → | Back/forward 5 seconds |
| , . | Pause and show the previous/next frame |
| ↑ ↓ | Volume up/down 5% |
| M | Mute |
| [ ] | Slower/faster |
| 1 2 | Contrast −1/+1 |
| 3 4 | Brightness −1/+1 |
| 5 6 | Gamma −1/+1 |
| 7 8 | Saturation −1/+1 |
| ⌘K | Rotate 90° clockwise |
| ⌘← ⌘→ | Previous/next media file in the folder, in Finder's name order |
| J ⇧J | Next/previous subtitle track; off comes after the last |
| Z ⇧Z | Subtitles 0.1 seconds earlier/later |
| ⇧F ⇧G | Subtitle size −0.1/+0.1 |
| R ⇧R | Subtitles up/down |
| F | Full screen |
| I | Statistics |
| ⌘O | Open a file |
| ⇧⌘O | Open a URL |
| ⌘, | [Settings](settings.md#settings-window) |

The `Playback`, `Video`, `Subtitles` and `View` menus list the same actions. Change shortcuts on the [Shortcuts page](settings.md#settings-window) of Settings or in [`input.conf`](settings.md#inputconf).

## Next steps

- [Settings](settings.md): the settings window, `settings.json` and `input.conf`
- [MCP](mcp.md): let AI agents control Flow
- [Module development](module-sdk.md): extend Flow
