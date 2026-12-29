# Requirements

> What Flow does and will do, by area. `[x]` is done; `— unplanned` has no plan or design yet.

See [Architecture](architecture.md) for the design.

## PLAY Playback

- [x] PLAY-01 Play MP4 and MOV with FFmpeg demuxing and VideoToolbox hardware decoding
- [x] PLAY-02 Open local files from the menu or by drag and drop
- [x] PLAY-03 Play, pause, seek, volume, and speed
- [x] PLAY-04 Other containers such as MKV, and software decoding (dav1d, libavcodec)
- [x] PLAY-05 Network sources (SMB, WebDAV, HTTP, HLS)
- [x] PLAY-06 Thumbnails on the seek bar
- [x] PLAY-07 Loudness normalization
- [ ] PLAY-08 Playlist: continue with the next episode in the folder, previous/next — unplanned
- [ ] PLAY-09 Audio and video track selection, external audio tracks — unplanned
- [ ] PLAY-10 Chapters: read, jump to, and mark on the seek bar — unplanned
- [x] PLAY-11 Step frames forward and back
- [ ] PLAY-12 Screenshots, with or without subtitles — unplanned
- [ ] PLAY-13 Audio delay (`audio.delay`) and output device selection — unplanned
- [ ] PLAY-14 Multichannel and spatial audio (AirPods head tracking) — unplanned
- [ ] PLAY-15 Video page URLs, resolved with yt-dlp — unplanned
- [ ] PLAY-16 Audio passthrough (AC-3, E-AC-3, DTS over HDMI or optical to a receiver)
- [ ] PLAY-17 Loop a file, a playlist, or an A-B section — unplanned
- [ ] PLAY-18 Discs: DVD (`VIDEO_TS`) and Blu-ray (`BDMV`) folders and ISO images — unplanned
- [ ] PLAY-19 Equalizer — unplanned
- [ ] PLAY-20 Audio filters, such as dynamic range compression — unplanned
- [ ] PLAY-21 MKV editions, ordered chapters, and linked segments — unplanned

## VID Video

- [x] VID-01 Metal display with aspect-correct scaling and rotation
- [x] VID-02 HDR (HDR10, HLG) shown correctly with EDR
- [x] VID-03 Run render nodes (hook scheduling, scratch textures)
- [x] VID-04 Built-in high-quality scalers, selectable in PIPE-05
- [x] VID-05 Built-in sharpening
- [x] VID-06 Statistics OSD (decoding, color, dropped frames, GPU time)
- [ ] VID-07 Dolby Vision (P5, P8)
- [x] VID-08 Frame Graph runtime
- [x] VID-09 Color adjustment (brightness, contrast, saturation, gamma)
- [ ] VID-10 Deinterlacing
- [ ] VID-11 Crop, zoom, pan, and aspect ratio override — unplanned
- [ ] VID-12 Switch the display's refresh rate to the video's frame rate

## SUB Subtitles

- [x] SUB-01 Select embedded subtitle tracks
- [x] SUB-02 Render subtitles (SRT, ASS)
- [x] SUB-03 Adjust subtitle delay, size, and position
- [ ] SUB-04 Load external subtitles (drag and drop, files with the same name)
- [ ] SUB-05 Detect subtitle encodings (Big5, GBK, Shift_JIS, and others) — unplanned
- [ ] SUB-06 Show two subtitles at once
- [ ] SUB-07 Render bitmap subtitles (PGS, VobSub)
- [ ] SUB-08 Search and download subtitles online — unplanned
- [ ] SUB-09 Text subtitle style (font, color, outline, shadow, background) and ASS style overrides — unplanned

## AI Neural networks

- [ ] AI-01 Neural super resolution
- [ ] AI-02 Neural denoising
- [ ] AI-03 Switch quality automatically to fit a GPU budget (Governor)
- [ ] AI-04 Built-in frame interpolation, without an external VapourSynth plugin

## PIPE Custom rendering pipeline

- [x] PIPE-01 Import mpv-compatible GLSL user shaders (`.glsl`)
- [x] PIPE-02 Import Metal user shaders (`.metal`, Flow Shader ABI)
- [x] PIPE-03 Mix GLSL and Metal shaders in any order (`render.display-nodes`)
- [x] PIPE-04 Adjust node parameters, including `//!PARAM`, during playback
- [x] PIPE-05 Choose the scaler, tone mapping, and dither
- [x] PIPE-06 Choose the scaling light (`render.scale-light`)
- [x] PIPE-07 Edit the Frame Graph: add, remove, reorder, and bypass nodes
- [x] PIPE-08 VapourSynth script nodes (`.vpy`)
- [x] PIPE-09 Report shaders that fail to compile, hooks that don't fire, and timeouts, without stopping playback
- [x] PIPE-10 Show the compiled pipeline: where each node runs, why one was skipped, its pass, and its time
- [x] PIPE-11 SVP Manager frame interpolation, controlled by SVP over mpv-compatible JSON IPC, with its profiles chosen in SVP

## MOD Modules

- [ ] MOD-01 Third-party modules: loaded in process through a C ABI, in any language, with everything the Module API offers
- [x] MOD-02 Swift SDK (FlowModuleSDK)
- [x] MOD-03 Install, update, and uninstall modules from a `.flowmodule` file or a GitHub URL
- [x] MOD-04 Community Modules, installed from the settings window
- [x] MOD-05 The module development tool `flow-module`, installed with Homebrew
- [x] MOD-06 Disable an external module that crashes Flow, and say so

## PLAT Platform

- [x] PLAT-01 macOS app
- [x] PLAT-02 Now Playing and media keys
- [ ] PLAT-03 App Intents and Shortcuts
- [x] PLAT-04 Licenses and third-party notices in the About window
- [x] PLAT-05 Distribution: GitHub Release (DMG, Developer ID signed and notarized, with the source of LGPL components) and Homebrew Cask
- [x] PLAT-06 MCP server: AI agents control the player with Commands and Properties and read its state and statistics
- [x] PLAT-07 Keyboard shortcuts
- [ ] PLAT-08 Keep the display and system awake during playback — unplanned
- [x] PLAT-09 File associations (Open With) and a URL scheme
- [ ] PLAT-10 Trackpad gestures (swipe to seek, adjust volume) — unplanned
- [ ] PLAT-11 Accessibility with VoiceOver and the keyboard — unplanned
- [ ] PLAT-12 Check for new versions and say so, without updating automatically — unplanned
- [ ] PLAT-13 Recent files in the Dock menu and `File > Open Recent` — unplanned
- [x] PLAT-14 Command line tool: open files from a terminal, or run a Command in the running Flow

## CFG Settings

- [x] CFG-01 Merge settings in layers (defaults < user < file < runtime)
- [x] CFG-02 Apply edits to `settings.json` when it is saved
- [x] CFG-03 Key bindings in `input.conf`
- [x] CFG-04 The settings window reads and writes `settings.json`, keeping its comments and order

## UI Interface

- [x] UI-01 A control bar that can be moved and stays there
- [x] UI-02 A header, with the window buttons, that shows and hides with the control bar
- [x] UI-03 Double-click the video for full screen
- [x] UI-04 A panel to adjust color, subtitles, and other common settings during playback
- [x] UI-05 Settings window
- [x] UI-06 Several languages (String Catalog)
- [x] UI-07 Shortcuts page in the settings window
- [x] UI-08 Welcome window when no video is open (open a file, recently played)
- [ ] UI-09 OSD feedback for volume, seeking, speed, and track changes — unplanned
- [ ] UI-10 Keep the window on top; size it to 50%, 100%, or 200% — unplanned
- [ ] UI-11 Mini player and audio-only mode — unplanned
- [x] UI-12 Modules page in the settings window: enable and disable modules and see their state

## LIB Library

- [x] LIB-01 Playback history and resuming
- [ ] LIB-02 Media library

## PERF Performance

- [x] PERF-01 4K HDR HEVC 60 fps playback under 16% CPU, including `VTDecoderXPCService` (M4 Max)
- [x] PERF-02 First frame within 300 ms of launch when the app isn't running
- [ ] PERF-03 Smooth 8K HEVC and AV1 playback where the hardware supports it
- [x] PERF-04 No rendering and no power use while paused
- [x] PERF-05 Benchmark infrastructure: `FlowMetrics`, package-benchmark, and size reports
- [x] PERF-06 CI asserts `DisplayPlan` pass counts and zero-copy
- [x] PERF-07 Baseline and abstraction tax budget for the minimal scenario
