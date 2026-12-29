# Subtitles

> How subtitle tracks are decoded, chosen, rendered ahead, and handed to the Display Graph. Overview: [`architecture.md`](../architecture.md).

The core defines `SubtitleDecoder` (packets to `SubtitleEvent`s) and `SubtitleRenderer` (events to `OverlayFrame`s), and handles track selection, threading, and timing. Modules do the decoding and drawing: `FlowFFmpeg` decodes text subtitles (see [FFmpeg](modules.md#ffmpeg); formats in [`codecs.md`](../codecs.md#subtitles)), `FlowLibass` draws them (see [Rendering](#rendering)), and the display runtime composites the overlay (see [Built-in steps](rendering.md#built-in-steps)).

## Contract

`FlowModuleAPI` defines factories for both, registered through `ModuleContext.components`, and these instance protocols:

```swift
public protocol SubtitleDecoder: AnyObject {
    var kind: SubtitleKind { get }     // .ass or .bitmap; stable after make, picks the renderer
    var assHeader: String? { get }     // styles of a text track; nil for bitmaps
    // Appends to `events`, which the core reuses, so a packet allocates no array.
    func decode(_ packet: Packet, into events: inout [SubtitleEvent]) throws
    func flush()
}

public protocol SubtitleRenderer: AnyObject {
    func add(_ event: SubtitleEvent)
    func flush()
    /// nil: nothing visible. Unchanged content returns the same OverlayFrame (the same image).
    func render(at time: MediaTime, target: OverlayTarget, style: SubtitleStyle) -> OverlayFrame?
}
```

| Type | Content |
| --- | --- |
| `SubtitleFormat` | Codec, codec tag, extradata (tx3g sample description, ASS header, VobSub palette), and canvas size |
| `SubtitleEvent.ass` | Every text subtitle: time and an event line in Matroska's format, which libavcodec emits and `ass_process_chunk` takes, so neither side converts |
| `SubtitleEvent.bitmap` | Canvas size and premultiplied BGRA rectangles; none clears the screen |
| `OverlayTarget` | Drawable size, and where the picture is in it |
| `SubtitleStyle` | `sub.scale` and `sub.pos` |
| `OverlayFrame` | An IOSurface-backed, premultiplied sRGB BGRA image, its position, and the target it was drawn for. If the output size differs, it is scaled to fit and centered |

- An event with a `nil` duration lasts until the next one.
- `make` runs on the control plane and may block; everything after it runs on the Subtitle thread. The renderer factory gets the container's attachments, i.e. embedded fonts.
- **Choice**: decoders are tried by `support` (`.hardware` before `.software`), then by [preference order](engine.md#decoding). A decoder counts only together with a renderer that draws its `kind`; otherwise the next decoder is tried. Without a usable pair, subtitles are off and playback continues.
- A display runtime without the `overlay` step counts as having no renderer. Switching to one turns subtitles off, and switching back does not turn them on again until a track is selected (see [Runtime interface](rendering.md#runtime-interface)).
- **Failure**: if `decode` throws, the track is turned off and `sub.track` becomes `nil`; no other decoder is tried. A decoder should skip corrupt packets instead of throwing.

## Track selection

`sub.track` (mpv `sid`) is the 1-based number of a subtitle track in container order, or `nil` for off. It always holds the track actually playing (see [`properties.md`](../properties.md#subtitles)). The read-only `playback.tracks` lists every track (see [`properties.md`](../properties.md#playback)).

**On load**, the core picks a track before `fileLoaded`:

1. It goes through the system's preferred languages and takes the first one any subtitle track is in. ISO 639-2 B and T codes and BCP 47 tags of a language are equal.
2. Among tracks in that language, one that names the preferred script wins over one that names none (e.g. `zh-Hant` or `zh-TW` over `chi`), and one that also has the preferred region (e.g. `pt-BR`) wins over both. A track in another script does not match. Then the default flag and container order decide.
3. If no language matches, it takes the first track flagged default, else subtitles stay off.

libavformat reads Matroska's ISO 639-2 language but not its BCP 47 one. When a tag names neither script nor region, the title fills them in: names in English or the language itself (`Português (Brasil)`, `繁體中文`), language tags (`zh-TW`, `fr-CA`), and common Chinese labels (`CHT`, `CHS`). A name must be a whole word and not part of the language's own name (`Serbian` does not name Serbia). A title that names two scripts counts as naming none.

**Switching** during playback:

- The Demux thread stops routing the old track first; otherwise it would fill a ring nobody reads and starve video and audio. Then the old Subtitle thread stops, and a new decoder and renderer are made in the background from the factories registered at that moment.
- `sub.track` and `playback.tracks` are then updated and `trackSwitched` is sent.
- Switches run in order with decoder fallbacks and audio format changes; a switch that has not started is skipped when a newer one is requested.
- The new track's earlier packets were already skipped, so the Demux thread seeks back to the keyframe at or before the playback position (or the last video and audio packets read, if those are earlier) and drops the video and audio packets it has already read. No new generation starts, so playback is not interrupted (like mpv's refresh seek). Media that cannot seek shows the track from the next packets on.

**No cost when off**: without a subtitle track playing, video, or a presenter, there is no Subtitle thread, packet queue, or overlay queue, the demuxer does not read subtitle tracks, and the Render thread only checks one flag.

## Adjustments

`sub.delay`, `sub.scale`, and `sub.pos` match mpv's `sub-delay`, `sub-scale`, and `sub-pos` (see [`properties.md`](../properties.md#subtitles)). A change renders again from the clock, also while paused.

- **Delay**: the Subtitle thread works in subtitle time (media time minus `sub.delay`) and converts back when it queues overlays, so the delay costs the Render thread nothing.
    - Ended events are kept for 10 seconds, so raising the delay by up to that much shows them again.
    - Subtitle packets are read interleaved with video and audio. A negative delay longer than the Demux read-ahead therefore shows events late, once they are decoded.
    - After a seek with a positive delay, an event from before the keyframe is missing until the next event.
- **Style**: a renderer applies what its format allows. `FlowLibass` scales the font of every event and moves only bottom events without an explicit position.

## Subtitle thread

`Flow.Subtitle` (userInitiated, see [Thread classes](engine.md#thread-classes)) exists only while a subtitle track plays.

- **Input**: packets are decoded as soon as they arrive. The Demux thread waits for the subtitle queue (`subtitlePacketCapacity`, 256) only when it is full, and the queue does not count toward the video and audio read-ahead.
- **Rendering ahead**: the thread probes the renderer at every event boundary and, while an event shows, once per video frame for animations. It stops `overlayLookahead` (0.5 seconds) past the clock and queues an entry only when the overlay changed.
- **Serial**: what is queued is replaced by starting a new serial and probing again. Three things do this:
    - **A seek** flushes decoder and renderer. After an exact seek, probing starts at the target. A keyframe seek or a [frame step](engine.md#frame-stepping) done by seeking lands on a frame, not on the target, so probing waits until that frame is known. The demuxer sends subtitle packets again from the keyframe before the target, including earlier ones still showing there (the contract of `Demuxer.seek`; for Matroska see [FFmpeg](modules.md#ffmpeg)).
    - **A late event**, one that starts before the time already probed, restarts from the clock.
    - **A new `OverlayTarget` or [adjustment](#adjustments)** restarts from the clock. The target comes from the current `DisplayPlan`; before there is a plan, subtitles are decoded but not drawn.

## Rendering

`FlowLibass` draws `.ass` events and depends only on the contract and libass, not on FFmpeg.

- **Instance**: each renderer has its own libass library, renderer, and track. Event lines go to libass unchanged, with times rounded down to milliseconds. libass cannot change an event once drawn, so when the next event ends an open-ended one, the track is cleared and the events still showing are added again.
- **Fonts**: attachments that are fonts, by MIME type or extension, and fonts in the script's `[Fonts]` section are loaded. All others come from Core Text, with Helvetica Neue as the default and Core Text's fallback for missing glyphs.
- **Layout**: against the picture, not the drawable, so subtitles stay out of the black bars.
- **Redrawing**: the image is redrawn only when libass reports a change or the target or style changed. One call can take tens of milliseconds with complex effects, which is why it runs ahead on its own thread. libass lays events out again on every call even if nothing changed, so while no visible event is animated and none starts or ends, the previous result is returned without calling it.
- **Overlay image**: glyphs are blended on the CPU into an IOSurface-backed BGRA `CVPixelBuffer` once per change, and the GPU samples it directly (listed in `scripts/zero-copy-allowlist`, counted by `FlowMetrics` as `cpuPixelAccess`). The image is as wide as the target and covers only the rows used, rounded up to an eighth of the height. This keeps the overlay queue small and leaves few distinct sizes. Each size has its own pool, at most three, and idle buffers live 10 seconds, long enough to be reused between subtitles.

## Overlay queue

`OverlayQueue` is an SPSC ring (`overlayCapacity`, 8) from the Subtitle thread to the Render thread. An entry has a start time, an `OverlayFrame` or `nil` to clear, and a serial; it is valid until the next entry starts.

- **Selection**: on each vsync the Render thread takes the entries due at the same media time it uses to choose the video frame. Entries of an old serial are dropped, but the current overlay stays until the first entry of the new serial, which is taken at once. A changed overlay is drawn even if the video frame did not change. Selection neither allocates nor blocks.
- **Refilling**: the Subtitle thread is woken when the queue drains to `overlayLowWater` (2), or when display time comes within half a lookahead of the next time to probe (`refillAt`). While paused, time stands still and neither happens (PERF-04). A forward [frame step](engine.md#frame-stepping) moves the clock and wakes it if needed.
- **Redrawing while paused**: after queueing an entry that is already due, such as after a seek or an adjustment, the Subtitle thread wakes the Render thread's run loop. It restarts vsync, draws one frame, and [stops again](rendering.md#idle-and-stalls).
- **Display Graph**: the plan has an `overlay` step only while an overlay queue is attached.
    - If a subtitle track plays at load, the first plan already includes the step, so no pipeline is built twice (PERF-02).
    - Attaching or detaching a queue later recompiles the graph. If the runtime must prepare the new plan first, the old pipeline keeps drawing without subtitles until it is ready (see [Compilation](rendering.md#compilation)).
    - If the runtime rejects the plan, the previous one stays (at load, one without the step is made), and subtitles are not drawn until the next track switch.
