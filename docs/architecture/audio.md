# Audio

> The audio outputs and what the core does to the samples. Clock and sync: [`engine.md`](engine.md#clock-and-av-sync); formats: [`codecs.md`](../codecs.md#audio).

`FlowAVAudio` provides the `AudioOutput` for decoded audio, built on AVAudioEngine. `FlowCoreAudio` plays passthrough bursts through the Core Audio HAL (see [Passthrough](#passthrough)).

## Audio graph

- **Nodes**: at any speed, one `AVAudioSourceNode` (interleaved Float32) feeds the output directly, without a mixer. The core applies volume and [loudness normalization](#loudness-normalization) before the output pulls the samples; time-stretching happens inside the render block (see [Playback speed](#playback-speed)).
- **Format**: the sample rate follows the device, and the decoder resamples to it off the real-time thread. The core resamples only to follow the display (see [Resampling](#resampling)). Output is stereo at most; the decoder downmixes.
- **Full scale**: the downmix does not normalize its coefficients (center and surrounds at -3 dB), so it is as loud as a stereo track, but 5.1 can reach 2.4 times full scale. Lossy codecs overshoot slightly too. The core therefore limits peaks on the Audio decode thread before the PCM ring:
    - A write that would exceed full scale lowers the gain to 1/peak within 1 ms, and clips samples on the way. The gain then recovers at 12 dB/s.
    - The gain never goes below -12 dB, which covers 7.1 (3.1 times full scale). A larger peak, such as from a corrupt packet, is clipped, so it cannot mute what follows.
    - Within full scale the samples are unchanged and only scanned. Each generation starts at gain 1. Passthrough bypasses the limiter.
- **Format change**: when the device's rate or channel count changes, the output calls `AudioRenderSource.outputFormatDidChange()` and keeps playing the old format, converted by the output unit. The core stops the output on `Flow.AudioControl`, adopts the new format with `AudioOutput.updateFormat()`, replaces the PCM ring, makes a new decoder, and decodes again from the playback position (as in [Decoding](engine.md#decoding)). Notifications are handled in order, and one for a format already adopted does nothing.

## Render

The render callback is hard real-time (see [Thread classes](engine.md#thread-classes)). It calls only the core's `AudioRenderSource` and the time-stretch audio unit, reads atomics, and computes: no locks, allocations, logging, or signposts.

- The render block captures nothing and finds its state through a fixed slot, so Swift does no reference counting on the render thread.
- `OutputTimeline` in `FlowModuleAPI`, shared by every `AudioOutput`, stamps each pull with its sample time and when it is heard. The sample time jumps when the output is discontinuous or drops samples.
- The rule covers Flow's callback only. Core Audio takes a lock of its own once per IO cycle, outside it.
- To measure the callback, write only timestamps to a ring buffer and emit signposts from another thread.

## Playback speed

Speed is a parameter of the data path, like volume. `setRate` and `flush` only write atomics, and the render thread applies them on its next buffer without stopping the engine or changing the graph. Restarting the engine takes about 290-440 ms on AirPods Pro, loses samples already pulled, and moves the clock back.

- **Time-stretch**: the render block drives `AUNewTimePitch`, which keeps the pitch, directly rather than as a graph node. Reset, rate changes, and rendering all happen on the render thread, so they never race.
- **Normal speed** skips the time-stretcher: no added latency or cost.
- **Entering**: the unit is reset and fed one delay (4096 frames) at rate 1, discarding its output. At rate 1 the unit is a bit-exact delay, so its next output continues at the next sample.
- **Leaving**: after one delay at rate 1, the unit's pending output is exactly the last frames fed to it. These are played from a history buffer, then pulling goes direct. Neither way loses or repeats a sample.
- **Timestamps**: the sample time counts frames pulled, so it does not jump on entering or leaving and the clock is not re-anchored. It jumps only on a real discontinuity: a restart, an overload, or a `flush` that drops audio in the time-stretcher. While stretching, the unit's latency `a + b / rate` is added; both terms are calibrated from the values the unit reports at rates 1 and 2.

## Resampling

While `display-resample` is locked (see [Clock and A/V sync](engine.md#clock-and-av-sync)), the core's `PCMResampler` adjusts the audio speed on the Audio render thread. It is part of synchronization, so like volume it is in the core and works with any `AudioOutput`. Format conversion stays with the decoder.

- **Filter**: polyphase windowed sinc with 32 taps, a Kaiser window (β 8), 256 phases with linear interpolation, and a cutoff at 0.95 of Nyquist. All instances share one coefficient table.
- **Range**: 1 ± 1.36%, which covers the 1.2% video speed band, 0.05% clock adjustment, and 0.1% drift correction. A ratio outside it is a fault and returns to direct playback.
- **Quality**: a 1 kHz sine keeps a 93 dB signal-to-noise ratio. At 48 kHz, 20 kHz is down about 0.1 dB; at 44.1 kHz the response is flat to about 18 kHz and down about 2.2 dB at 20 kHz.
- **Cost**: about 68K instructions for 1024 stereo frames. It works in chunks of 512 frames, so no frame count allocates.
- **Continuity**: unlocked, samples pass straight through. Entering reads 17 frames ahead once and continues at the next sample. Leaving shifts the phase to a whole frame at 0.1% at most and plays the read-ahead. No sample is lost or repeated. The state is cleared by a new generation, when playback resumes after a forward frame step, and when the output is replaced.
- **Time**: the media time heard is the filter's fractional position mapped through the PCM segments, so it stays correct across audio gaps and the filter adds nothing to the output latency.

## Loudness normalization

`audio.normalize` (off by default, savable) brings program loudness to -18 LUFS. It is in the core and works with any `AudioOutput`.

- **Measured, not read from tags**: MP4 and MOV videos rarely carry ReplayGain or R128 tags. `LoudnessMeter` computes integrated loudness by ITU-R BS.1770-4, the method EBU R128 uses: K-weighting designed for the sample rate, 400 ms blocks every 100 ms, a -70 LUFS absolute gate, and a -10 LU relative gate. Each channel weighs 1. The target is ReplayGain 2.0's; the -23 LUFS of EBU R128 is for broadcast and too quiet for most video.
- **Gain**: `-18 - integrated` dB, at most +12 dB. A boost also stays within the headroom between the highest sample peak so far and -1 dBFS, though the peak never pushes the gain below 0 dB. Only the overall level changes; dynamics are not compressed, so a film that already peaks near full scale is barely boosted.
- **Measuring**: on the Audio decode thread, on the samples written to the PCM ring, after the [peak limiter](#audio-graph), so the headroom holds for what is played. Blocks accumulate in a fixed histogram of 0.1 LU bins. The measurement runs from load, across seeks and output format changes. Off, nothing is measured; turned on again, it continues from what it had.
- **Applying**: the Audio render thread multiplies the samples by volume and loudness gain. A lower gain ramps within one buffer, like volume. A rise is limited to 3 dB/s, so an early estimate from little audio does not swell the sound. After silence (start, seek, or resuming from a forward frame step) the current gain applies at once. Decoding runs 0.25-0.5 seconds ahead (`audioLowWater` to `audioHighWater`), so a higher peak lowers the gain before it is heard.
- **Speed**: measured before time-stretching, in media time, so `playback.rate` does not affect it.
- **Cost**: off, one atomic read per decode write and per render buffer.

## Passthrough

With `audio.passthrough` on (off by default, savable), AC-3, E-AC-3, DTS, and TrueHD are sent undecoded to a receiver or TV as IEC 61937 bursts (PLAY-16). This needs `playback.rate` 1 and an audio output whose device accepts the track's bursts; otherwise the track is decoded.

- **Carrier**: bursts use the PCM ring and `AudioRenderSource` like decoded audio. `PCMFormat.passthrough` marks them; each 16-bit word is one Float32 sample (`word / 32768`), which is exactly reversible. The format is that of the IEC 61937 carrier, e.g. four times the sample rate for E-AC-3. The decoder factory packs the bursts, such as [FFmpeg](modules.md#ffmpeg) with its spdif muxer.
- **Samples are untouched**: no volume, loudness normalization, limiter, or time-stretch. The receiver sets the volume. At volume 0 or muted, silence is sent, which is also what lies between bursts.
- **Choice**: the first decoder factory that reports a burst format decides it. Then the first output that accepts the format and adopts it exactly is opened, and a packer is made. If any step fails, the track is decoded to PCM for the first output that opens.
- **Switching**: when `audio.passthrough`, `playback.rate`, or the device changes whether bursts can be sent, the pipeline stops the output, makes a new output, PCM ring, and decoder or packer, and decodes again from the playback position. Paused playback stays paused. If a packer fails, the track is decoded from then on.
- **Sync**: bursts cannot be resampled, so passthrough syncs in `audio` mode, not `display-resample` (see [Clock and A/V sync](engine.md#clock-and-av-sync)).

AVAudioEngine outputs only mixable PCM, so `FlowCoreAudio` takes the device exclusively, like mpv's `coreaudio_exclusive`. It accepts only bursts; decoded audio goes to `FlowAVAudio`.

- **Device**: the system's default output device, when no other process holds it and one of its streams has a suitable physical format.
- **Format**: 16-bit native-endian, with the bursts' sample rate and channel count. `kAudioFormat60958AC3` is preferred over non-mixable integer PCM. Mixable formats are never used, since the HAL may alter their samples.
- **Starting**: `start` takes hog mode, turns mixing off if the device allows it, sets the stream's physical format and waits for the device to switch, then starts the IO proc. The IO proc follows the rules of [Render](#render), and other streams of the device get silence. Latency includes device, stream, safety offset, and IO buffer.
- **Restoring**: `stop` (pausing included), a failed `start`, and releasing the output put back only what was changed: format, mixing, then hog mode. Every step is tried, and failures are only logged. Within the process, one output at a time can claim a device. Deactivating the module, which is also the last step of quitting, stops and restores everything. If hog mode could not be released, the next `start` takes it over.
- **Device changes**: while playing, a change of default device, of the device's presence or owner, or of the stream's format is reported with `outputFormatDidChange()`. The core then returns to PCM, or starts again on a new device that accepts the bursts. If the device changed or another process took it while stopped, `start` reports it and fails.
- **Time**: the clock follows the output's sample time as usual, since a burst lasts as long as the audio in it (1536 frames for AC-3). Trimming to a seek target or resume point can cut the first burst; a receiver skips data without a preamble. The receiver's decoding delay cannot be queried and is not compensated.

## Devices and latency

- **IO buffer**: 1024 frames, twice the default, which halves the number of IO cycles and their fixed cost. Latency compensation covers the extra 10 ms, so only pause and volume respond later. The size is clamped to the device's range and set again on every start.
- **Latency**: device, stream, safety offset, and IO buffer, queried on every start and device change. The render thread adds the time-stretcher's latency (see [Playback speed](#playback-speed)).
- **Device change**: AVAudioEngine stops itself, and the output restarts it on the new device; if the format differs, see Format change in [Audio graph](#audio-graph). A device changed while stopped is noticed by `start`.

## Lifecycle

- **Threads**: `start`, `stop`, and `updateFormat` run on the core's `Flow.AudioControl` queue, where they may block on the device (see [Thread model](engine.md#thread-model)). `setRate`, `flush`, and reading `format` never wait for them.
- **Pause** stops the engine and frees its IO resources. `AVAudioEngine.pause()` is not used: after it, host time resumes from where it paused and lags by the length of the pause.
- **Warm-up**: activating the module creates an output unit once in the background, which loads the audio HAL and its plug-ins (about 65 ms on an M4 Max). It opens no device IO (PERF-02).
