# Supported formats

> The containers and the video, audio, and subtitle codecs Flow plays.

## Containers

| Format | File extensions |
| --- | --- |
| MPEG-4 | `.mp4`, `.m4v`, `.m4a` |
| QuickTime | `.mov` |
| Matroska | `.mkv`, `.mka` |
| WebM | `.webm` |
| MPEG-TS | `.ts`, `.m2ts`, `.mts` |
| AVI | `.avi` |
| FLV | `.flv` |
| Ogg | `.ogg`, `.oga`, `.opus` |
| FLAC | `.flac` |
| MP3 | `.mp3` |
| AAC (ADTS) | `.aac` |
| WAV | `.wav` |
| HLS | `.m3u8` |

Flow opens local files and `http`, `https`, WebDAV (`dav`, `davs`), and SMB (`smb`) URLs. A URL may hold a user name and password, such as `smb://user:pass@nas.local/share/movie.mkv`.

HLS:

- Playlists come from `http` or `https` URLs or a local `.m3u8` file, with MPEG-TS or fMP4 segments.
- With several variants, Flow plays the one with the highest bandwidth.
- A live stream has no duration, and its playback position cannot be changed.
- Encrypted streams (AES-128, SAMPLE-AES) are not supported, and WebVTT subtitles in HLS are not shown.

## Video

| Codec | Support |
| --- | --- |
| H.264 (AVC) | 8-bit and 10-bit; 4:2:0, 4:2:2, 4:4:4, and monochrome. Baseline, Main, and High decode in hardware; High 10, High 4:2:2, and High 4:4:4 in software |
| HEVC (H.265) | 8-bit, 10-bit, and 12-bit; Main, Main 10, Main 12, Main Still Picture, and Range Extensions in 4:2:2, 4:4:4, and monochrome. 12-bit decodes in software |
| ProRes | 422 Proxy, 422 LT, 422, 422 HQ, 4444, 4444 XQ |
| VP9 | 8-bit, 10-bit, and 12-bit. 8-bit and 10-bit 4:2:0 (profiles 0 and 2) decode in hardware; 12-bit and profiles 1 and 3 (4:2:2, 4:4:4) in software |
| AV1 | 8-bit, 10-bit, and 12-bit; Main (4:2:0, monochrome), High (4:4:4), Professional (4:2:2, 12-bit). Main decodes in hardware on chips with an AV1 decoder (M3 and later), everything else in software with dav1d. Film grain is applied. In MP4, MKV, WebM, and FLV |
| VP8 | Software |
| MPEG-1, MPEG-2 | 4:2:0 and 4:2:2 (MPEG-2 4:2:2 Profile), software |
| MPEG-4 Part 2 | Simple and Advanced Simple (with B-frames), software |

- **Hardware first**: it costs less CPU time and power. FFmpeg or dav1d decodes in software what the hardware cannot. If the hardware decoder cannot start or fails during playback, H.264, HEVC, VP9, and AV1 continue in software.
- **ProRes**: chips without a ProRes engine use the system's software decoder. 4444 keeps its 12 bits; its alpha channel is ignored and the picture is opaque.
- **HEVC 4:2:2 and 4:4:4**: decoded in software on chips without a hardware decoder for them (the M4 Max has one).
- **RGB**: H.264 (High 4:4:4 Predictive, up to 10-bit), HEVC, VP9 (profiles 1 and 3), and AV1, up to 12-bit, decode in software; HEVC uses the hardware on chips with a 4:4:4 decoder.
- **Interlaced video**: shown frame by frame as stored, without deinterlacing. Interlaced H.264 (PAFF, MBAFF) decodes in software because the hardware decoder refuses it (M4 Max).
- **Soft telecine** (3:2 pulldown flags): H.264 and MPEG-2 in MP4, MOV, and MPEG-TS play at 23.976 fps, each frame shown 3:2 on 60 Hz and 120 Hz displays. In MKV the refresh rate follows the container's frame rate instead.
- **HDR**: HDR10 and HLG show at HDR brightness on displays with EDR, where by default the system tone maps for the display's range and brightness (see [`render.tonemap`](properties.md#rendering)). Other displays show SDR.
- Rotation and pixel aspect ratio stored in the file are applied.
- **Not supported**: ProRes RAW, Theora, H.264 above 10-bit, any codec at 14-bit or more, AV1 in MPEG-TS, and VP9 4:4:0.

## Audio

| Codec | Notes |
| --- | --- |
| AAC | Includes LATM in MPEG-TS (some DVB and ISDB-Tb broadcasts) |
| ALAC | Apple Lossless |
| MP3 | |
| FLAC | Lossless |
| Opus | |
| Vorbis | |
| PCM | Uncompressed, including Blu-ray LPCM |
| AC-3 | Dolby Digital |
| E-AC-3 | Dolby Digital Plus, without Atmos objects |
| DTS | Includes DTS-HD Master Audio and DTS Express |
| TrueHD | Dolby TrueHD, without Atmos objects |

Multichannel audio is downmixed to stereo, except with [`audio.passthrough`](properties.md#audio).

## Subtitles

| Format | Notes |
| --- | --- |
| ASS/SSA | Embedded in MKV; styles and effects are rendered in full |
| SRT (SubRip) | Embedded in MKV |
| WebVTT | Embedded in MKV and WebM |
| mov_text | Timed text (tx3g) embedded in MP4 and MOV |

- Flow picks the subtitle track that matches the system's preferred languages, else one flagged as default (see [Track selection](architecture/subtitles.md#track-selection)). Pick another track or turn subtitles off in the `Subtitles` menu, with J and ⇧J, or through [`sub.track`](properties.md#subtitles).
- Subtitles on HDR video show at SDR white.
- ASS subtitles use the fonts attached to the MKV, else the system's.
- Bitmap subtitles (PGS, VobSub) and external subtitle files are not supported.

## Playback rules

- With several video or audio tracks, Flow plays the one flagged as default, else the first. They cannot be switched.
- If only the video or only the audio can be decoded, Flow plays that one. If neither can, it shows why. If audio decoding fails during playback, the video goes on without sound.
- Flow skips the damaged parts of a file and plays on.
