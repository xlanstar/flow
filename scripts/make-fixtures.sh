#!/usr/bin/env bash
# Generated media: small test clips for module and integration tests and, with --bench, longer Playback benchmark clips.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/make-fixtures.sh [--bench] [--force] [--help]

Writes clips to Benchmarks/Corpus/Generated/ with Homebrew ffmpeg (development tool only;
never shipped). Existing files are kept unless --force.

Default: test clips (each <= 2 s) for module and integration tests

  h264-aac.mp4         H.264 High 8-bit + AAC 48 kHz stereo
  hevc10-aac.mov       HEVC Main10 + AAC 44.1 kHz stereo
  hevc10-hdr10.mp4     HEVC Main10 BT.2020 PQ with HDR10 SEI (mastering display, content light level), no audio
  h264-rotate90.mp4    H.264 with a 90° clockwise display matrix
  h264-video-only.mp4  H.264, no audio
  alac-audio-only.m4a  ALAC 48 kHz stereo, no video
  h264-sar.mp4         H.264 with 4:3 sample aspect ratio (pasp)
  h264-gray.mp4        H.264 High 4:0:0 (monochrome), no audio
  hevc-gray.mp4        HEVC RExt 4:0:0 8-bit (Monochrome), no audio
  hevc10-gray.mp4      HEVC RExt 4:0:0 10-bit (Monochrome 10), no audio
  hevc-yuv422.mp4      HEVC RExt 4:2:2 8-bit, lossless chroma pattern (below), no audio
  hevc10-yuv422.mp4    HEVC RExt 4:2:2 10-bit, lossless chroma pattern, no audio
  hevc-yuv444.mp4      HEVC RExt 4:4:4 8-bit, lossless chroma pattern, no audio
  hevc10-yuv444.mp4    HEVC RExt 4:4:4 10-bit, lossless chroma pattern, no audio
  hevc12-yuv422.mp4    HEVC RExt 4:2:2 12-bit, lossless chroma pattern, no audio
  h264-10bit-yuv422.mp4
                       H.264 High 4:4:4 Predictive 4:2:2 10-bit, lossless chroma pattern, no audio
  vp9-yuv444.webm      VP9 profile 1 4:4:4 8-bit, lossless chroma pattern, no audio
  h264-gbr.mp4         H.264 High 4:4:4 Predictive RGB 8-bit (identity matrix, full range), lossless RGB pattern
                       (below), no audio
  hevc-gbr.mp4         HEVC RExt RGB 8-bit, lossless RGB pattern, no audio
  hevc10-gbr.mp4       HEVC RExt RGB 10-bit, lossless RGB pattern, no audio
  vp9-gbr.webm         VP9 profile 1 RGB 8-bit, lossless RGB pattern, no audio
  vp9-10bit-gbr.webm   VP9 profile 3 RGB 10-bit, lossless RGB pattern, no audio
  vp8.webm             VP8, no audio
  mpeg2.mkv            MPEG-2 Main with B-frames, no audio
  mpeg4.mp4            MPEG-4 Part 2 Advanced Simple with B-frames, no audio
  h264-movtext.mp4     H.264 + AAC + two mov_text subtitle tracks: eng (default) "First" 0.2-0.6 s,
                       "Second line" 0.9-1.3 s, "Third" 1.5-1.9 s; ger "Erste" 0-1 s, "Zweite" 1-2 s
  h264-movtext-titled.mp4
                       h264-movtext.mp4 with the title "SDH" on the eng track
  h264-chapters.mp4    h264-aac.mp4 with chapters "One" 0-1 s and "Two" 1-2 s (a QuickTime chapter track and chpl)
  prores-422hq.mov     ProRes 422 HQ (apch), 4:2:2 10-bit, no audio
  prores-4444.mov      ProRes 4444 (ap4h), 4:4:4 12-bit with an alpha channel (alpha 0 in the left half), no audio
  hevc-bpyramid-pts-dts.mp4
                       HEVC lossless, frame N has luma 16 + 3N; B-pyramid (4 B-frames) with an open GOP
                       (CRA at frame 30); PTS overwritten with DTS from 0, as broken muxers write
  h264-1080i-tff.mp4   H.264 1920x1080 29.97 fps interlaced (MBAFF), top field first, 1 s: fields of a 59.94 fps
                       source, field code (below) 0, 1, 2, ...
  h264-480i-bff.mp4    H.264 720x480 29.97 fps interlaced (MBAFF), bottom field first, BT.601, 1 s, the same fields
  h264-480i-telecine.mp4
                       H.264 720x480 29.97 fps interlaced, top field first, BT.601: 23.976 fps film with 3:2 pulldown
                       (fields AA BBB CC DDD); field code is the film frame
  h264-1080i-tff.ts    H.264 1920x1080 29.97 fps interlaced (MBAFF), top field first, 0.4 s in MPEG-TS, the same fields
  mpeg2-480i-tff.mkv   MPEG-2 Main 720x480 29.97 fps interlaced, top field first, BT.601, 0.5 s, the same fields
  h264-480i-soft-telecine.ts
                       H.264 720x480 progressive, BT.601, 1 s of 23.976 fps film soft telecined to 29.97 fps (x264
                       --pulldown 32: pic_struct repeats a field of every other frame), in MPEG-TS, no B-frames; field
                       code is the film frame
  h264-480i-soft-telecine.mp4
                       The same stream in MP4, whose sample durations average the film's 23.976 fps
  h264-480i-soft-telecine-bframes.mp4
                       The same film with two B-frames between P-frames: samples last 3 and 2 fields in turn in decode
                       order, so most do not last as long as their frame is shown
  prores-480i-bff.mov  ProRes 422 Proxy 720x480 29.97 fps interlaced, bottom field first, BT.601, 3 frames, the same
                       fields as h264-1080i-tff.mp4
  vp9-aac.mp4          VP9 profile 0 8-bit with alt-ref frames (hidden, sent in superframes) + AAC 48 kHz stereo
  vp9-10bit-pq.mp4     VP9 profile 2 10-bit BT.2020 PQ with alt-ref frames, no audio
  h264-aac.mkv         h264-aac.mp4 remuxed to Matroska (avcC CodecPrivate, AAC priming as codec delay)
  hevc10-aac.mkv       hevc10-aac.mov remuxed to Matroska (hvcC CodecPrivate)
  h264-rotate90.mkv    h264-rotate90.mp4 remuxed to Matroska (projection roll)
  vp9-opus.webm        VP9 profile 0 with alt-ref frames, 4:3 pixels as DisplayWidth/DisplayHeight + Opus 48 kHz
                       stereo
  vp9-10bit-hdr10.webm hevc10-hdr10.mp4 transcoded to VP9 profile 2: HDR10 metadata in Matroska's Colour only
  h264-subtitles.mkv   H.264 + AAC + ASS (eng, default) "First" 0.2-0.6 s, "Second line" 0.9-1.3 s (italic
                       "Second"), "Third" 1.5-1.9 s; SRT (ger) "Erste" 0-1 s, "Zweite" 1-2 s; WebVTT (fre)
                       "Premier" 0.3-0.8 s, "Deuxième" 1.1-1.6 s; an attached font (NotoSansLycian-Regular.ttf)
  h264-aac.ts          h264-aac.mp4 remuxed to MPEG-TS (Annex B, AAC in ADTS)
  hevc10-hdr10.m2ts    hevc10-hdr10.mp4 remuxed to M2TS (Annex B, HDR10 SEI in band)
  h264-aac.m2ts        h264-aac.mp4 remuxed to M2TS: FFmpeg writes the ADTS AAC as a private stream (type 0x06)
  h264-aac-latm.ts     h264-aac.mp4 remuxed to MPEG-TS with the AAC in LATM (LOAS, stream type 0x11), as DVB and
                       ISDB-Tb broadcasts carry it
  h264-private-data.m2ts
                       h264-aac.mp4's video + a private stream (type 0x06) of repeated text no probe identifies
  mpeg2.ts             mpeg2.mkv remuxed to MPEG-TS
  h264-aac-discontinuity.ts
                       Three 2 s MPEG-TS segments of H.264 (with noise at 12 Mbps, ~10 MB in all) + AAC,
                       concatenated: the second restarts the clock at 1.4 s, the third starts 0.5 s before the
                       33-bit wrap
  hls/multivariant.m3u8
                       HLS of h264-aac.mp4 in 0.5 s segments (one GOP each), VOD: multivariant.m3u8 lists ts.m3u8
                       (MPEG-TS segments, BANDWIDTH 200000) and high.m3u8 (the clip at 640x360, 800000);
                       fmp4.m3u8 has fMP4 segments with the init section in EXT-X-MAP
  hls/single-ts.m3u8, hls/single-fmp4.m3u8
                       ts.m3u8 and fmp4.m3u8 as one file each (single.ts, single.mp4), the segments and the init
                       section as EXT-X-BYTERANGE
  hls/multivariant-subtitles.m3u8
                       ts.m3u8 with a WebVTT subtitle rendition (subs.m3u8): "First" 0.2-0.8 s, "Second" 1.1-1.6 s
  h264-mp3.avi         H.264 High 8-bit (Annex B) + MP3 48 kHz stereo in AVI
  h264-aac.flv         h264-aac.mp4 remuxed to FLV (avcC in the first packet)
  vorbis-audio-only.ogg
                       Vorbis 48 kHz stereo in Ogg, no video
  flac-audio-only.flac FLAC 48 kHz stereo, no video
  mp3-audio-only.mp3   MP3 48 kHz stereo, no video
  aac-audio-only.aac   AAC 48 kHz stereo in raw ADTS, no video
  aac-he-vbr.aac       HE-AAC (AudioToolbox) VBR 48 kHz stereo in raw ADTS: the sine mixed with noise, so frame
                       sizes vary; the headers give the SBR core's 24 kHz, no video
  pcm-audio-only.wav   PCM s16le 48 kHz stereo, no video
  ac3-51.mp4           AC-3 5.1 48 kHz, the sine in the center channel only, no video
  ac3-51.ts            ac3-51.mp4's audio in MPEG-TS
  eac3-51.mkv          E-AC-3 5.1 48 kHz, center only, in Matroska
  dts-51.mkv           DTS 5.1 48 kHz, center only, in Matroska
  truehd-51.mkv        TrueHD 5.1 48 kHz, center only, in Matroska
  pcm-bluray-51.m2ts   Blu-ray LPCM 5.1 48 kHz, center only, in M2TS (HDMV type 0x80)
  pcm-bluray-51-loud.m2ts
                       Blu-ray LPCM 5.1 48 kHz, 1 s, a sine at 0.9 on every channel but the LFE: the stereo
                       downmix reaches 2.2x full scale
  av1-aac.mp4          AV1 Main 8-bit (SVT-AV1, hidden frames shown later) + AAC 48 kHz stereo; BT.709 in the
                       sequence header only (no colr box)
  av1-10bit-hdr10.mkv  AV1 Main 10-bit BT.2020 PQ, HDR10 metadata in metadata OBUs only (no MasteringMetadata),
                       no audio
  av1-grain.webm       AV1 Main 8-bit with film grain synthesis, no audio
  av1-yuv444.mkv       AV1 High 4:4:4 8-bit (aomenc), lossless chroma pattern, no audio
  av1.ivf, av1-10bit-hdr10.ivf, av1-grain.ivf, av1-yuv444.ivf
                       The AV1 clips above in IVF, for FlowDav1d's tests
  av1-10bit-yuv422.ivf AV1 Professional 4:2:2 10-bit (aomenc), lossless chroma pattern
  av1-12bit.ivf        AV1 Professional 4:2:0 12-bit (aomenc, which takes no 12-bit 4:2:2 or 4:4:4), lossless chroma
                       pattern
  av1-10bit-gray.ivf   av1-10bit-gray.mp4 in IVF, for FlowDav1d's tests
  av1-gbr.ivf          AV1 High RGB 8-bit (aomenc; BT.709 primaries, sRGB transfer, identity matrix: full range),
                       lossless RGB pattern
  av1-gray.ivf         AV1 Main 4:0:0 8-bit (monochrome, aomenc)
  av1-gray.mp4         av1-gray.ivf in MP4, for VideoToolbox's tests
  av1-10bit-hdr10.mp4  av1-10bit-hdr10.mkv in MP4, for VideoToolbox's tests
  av1-10bit-gray.mp4   AV1 Main 4:0:0 10-bit (monochrome, aomenc), no audio

Video: testsrc2, 320x180 30 fps, GOP 15 with B-frames, BT.709 limited range (VUI; colr box
except h264-video-only.mp4), except hevc10-hdr10.mp4, hevc-bpyramid-pts-dts.mp4, and the interlaced
clips. VP9 has alt-ref frames instead of B-frames and its color in the vpcC box only.

Field code of the interlaced clips: the top-left 64x32 luma has 16 + 8 * (N mod 25) in the rows of
the field from source frame N; pic_struct in the picture timing SEI gives the field order.

Chroma pattern (8-bit codes, x4 for 10-bit, x16 for 12-bit), still, so decoded planes equal the source exactly:
Y = 60 + row / 2 (integer division); chroma sample column c (in the chroma plane) has Cb 80, Cr 176
when c is even and Cb 176, Cr 80 when odd. No chroma location is signaled (4:2:2 is co-sited).

RGB pattern: the chroma pattern in G, B, R, the planes Y', Cb, Cr take (4:4:4): G = 60 + row / 2; column c has
B 80, R 176 when even and B 176, R 80 when odd.

--bench: Playback benchmark clips (Benchmarks/Corpus/corpus.json `generated` items), testsrc2 with
temporal noise at a fixed bitrate so decoding costs like real content (~320 MB total)

  bench-1080p24-h264.mp4          30 s 1920x1080 23.976 fps H.264 High 8-bit BT.709, 8 Mbps, GOP up to 10 s
                                  + AAC 48 kHz stereo (typical film encode)
  bench-2160p60-hevc10-hdr10.mp4  20 s 3840x2160 60 fps HEVC Main10 BT.2020 PQ with HDR10 SEI, 25 Mbps
                                  + AAC 48 kHz stereo (PERF-01)
  bench-1080p120-h264.mp4         30 s 1920x1080 119.88 fps H.264 High 8-bit BT.709, 16 Mbps, GOP up to 10 s
                                  + AAC 48 kHz stereo (frame interpolation's output for 120 Hz)
  bench-1080p24-h264-subtitles.mp4
                                  bench-1080p24-h264.mp4 remuxed with a default mov_text track: a 1.5 s cue
                                  every 2 s from 0.5 s
  bench-1080p24-prores.mov        15 s 1920x1080 23.976 fps ProRes 422 Proxy (4:2:2 10-bit) BT.709
                                  + AAC 48 kHz stereo; Proxy keeps the clip near 70 MB
  bench-1080p24-h264-ass.mkv      bench-1080p24-h264.mp4 remuxed to Matroska with a default ASS track, the cues of
                                  bench-1080p24-h264-subtitles.mp4 in FFmpeg's default ASS style
  bench-1080p24-h264.ts           bench-1080p24-h264.mp4 remuxed to MPEG-TS (Annex B, AAC in ADTS)
  bench-1080p24-h264-ac3.mp4      bench-1080p24-h264.mp4's video + AC-3 5.1 48 kHz at 448 kbps (Blu-ray and DVD
                                  surround), downmixed to stereo when played
  bench-1080p24-av1.mp4           bench-1080p24-h264.mp4's content as AV1 Main 8-bit (SVT-AV1), 4 Mbps, GOP up to
                                  10 s + AAC 48 kHz stereo
  bench-1080p24-av1-grain.mp4     bench-1080p24-av1.mp4 with film grain synthesis

AV1 clips need SVT-AV1 (in Homebrew ffmpeg) and, for 4:4:4, 4:2:2, and 4:0:0, aomenc (brew install aom). Soft
telecine needs the x264 CLI (brew install x264; Homebrew ffmpeg depends on it).
USAGE
}

force=false
bench=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force) force=true ;;
        --bench) bench=true ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 64 ;;
    esac
    shift
done

command -v ffmpeg >/dev/null || { echo "make-fixtures: ffmpeg not found (brew install ffmpeg)" >&2; exit 1; }
if [[ $bench == false ]]; then
    command -v aomenc >/dev/null || { echo "make-fixtures: aomenc not found (brew install aom)" >&2; exit 1; }
    command -v x264 >/dev/null || { echo "make-fixtures: x264 not found (brew install x264)" >&2; exit 1; }
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/Benchmarks/Corpus/Generated"
mkdir -p "$out"

readonly DURATION=2
readonly VIDEO_SOURCE="testsrc2=size=320x180:rate=30:duration=$DURATION"
# Tags the frames so the encoders write them into the VUI; `write_colr` adds the container's colr box.
readonly TAG_BT709="setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv"
readonly X264=(-c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p -g 15 -bf 2)
readonly AAC=(-c:a aac -b:a 96k)

ff() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }

fixture() {
    local name="$1"
    shift
    local path="$out/$name"
    if [[ -f $path && $force == false ]]; then
        echo "skip $name"
        return
    fi
    "$@" "$path.part.${name##*.}"
    mv "$path.part.${name##*.}" "$path"
    echo "made $name"
}

h264_aac() {
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" "${X264[@]}" "${AAC[@]}" -ac 2 -movflags +faststart+write_colr "$1"
}

hevc10_aac() {
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=44100:duration=$DURATION" \
        -c:v libx265 -preset veryfast -profile:v main10 -pix_fmt yuv420p10le -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2" -vf "$TAG_BT709" "${AAC[@]}" -ac 2 "$1"
}

# HDR10 values match the PERF-01 clip; x265 puts the SEI in the hvcC record as well as in band.
readonly X265_HDR10="hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400"

hevc10_hdr10() {
    ff -f lavfi -i "$VIDEO_SOURCE" \
        -vf "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv" \
        -c:v libx265 -preset veryfast -profile:v main10 -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2:$X265_HDR10" -an -movflags +write_colr "$1"
}

h264_rotate90() {
    local tmp="$1.tmp.mp4"
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" "${X264[@]}" -an -movflags +write_colr "$tmp"
    # Display matrix rotation is counter-clockwise; -90 shows the picture turned 90° clockwise.
    ff -display_rotation:v:0 -90 -i "$tmp" -c copy "$1"
    rm -f "$tmp"
}

# No colr box: color comes from the SPS VUI only.
h264_video_only() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" "${X264[@]}" -an "$1"
}

alac_audio_only() {
    ff -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" -c:a alac -ac 2 -vn "$1"
}

h264_sar() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709,setsar=4/3" "${X264[@]}" -an -movflags +write_colr "$1"
}

# x264 writes chroma_format_idc 0 in a High profile SPS.
h264_gray() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=gray,$TAG_BT709" \
        -c:v libx264 -preset veryfast -profile:v high -pix_fmt gray -g 15 -bf 2 -an -movflags +write_colr "$1"
}

# libx265 writes general_profile_idc 4 (format range extensions) for these.
hevc_gray() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=gray,$TAG_BT709" -c:v libx265 -preset veryfast -pix_fmt gray -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2" -an -movflags +write_colr "$1"
}

hevc10_gray() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=gray10le,$TAG_BT709" -c:v libx265 -preset veryfast -pix_fmt gray10le -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2" -an -movflags +write_colr "$1"
}

# The chroma pattern in pixel format $2 at code scale $3 (1 for 8-bit, 4 for 10-bit), losslessly coded by the rest.
chroma_pattern() {
    local path="$1" format="$2" scale="$3"
    shift 3
    ff -f lavfi -i "color=size=320x180:rate=30:duration=$DURATION" \
        -vf "format=$format,geq=lum='$scale*(60+trunc(Y/2))':cb='$scale*if(mod(X,2),176,80)':cr='$scale*if(mod(X,2),80,176)',$TAG_BT709" \
        -pix_fmt "$format" "$@" -an "$path"
}

hevc_chroma_pattern() {
    chroma_pattern "$1" "$2" "$3" -c:v libx265 -preset veryfast -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2:lossless=1" -movflags +write_colr
}

hevc_yuv422() { hevc_chroma_pattern "$1" yuv422p 1; }
hevc10_yuv422() { hevc_chroma_pattern "$1" yuv422p10le 4; }
hevc_yuv444() { hevc_chroma_pattern "$1" yuv444p 1; }
hevc10_yuv444() { hevc_chroma_pattern "$1" yuv444p10le 4; }
hevc12_yuv422() { hevc_chroma_pattern "$1" yuv422p12le 16; }

# Lossless x264 is High 4:4:4 Predictive whatever the chroma format.
h264_10bit_yuv422() {
    chroma_pattern "$1" yuv422p10le 4 -c:v libx264 -preset veryfast -qp 0 -g 15 -bf 2 -movflags +write_colr
}

vp9_yuv444_webm() { chroma_pattern "$1" yuv444p 1 -c:v libvpx-vp9 -lossless 1 -g 15 -deadline good -cpu-used 4; }

# The RGB pattern in planar GBR format $2 at code scale $3, tagged with the identity matrix and full range, losslessly
# coded by the rest.
rgb_pattern() {
    local path="$1" format="$2" scale="$3"
    shift 3
    ff -f lavfi -i "color=size=320x180:rate=30:duration=$DURATION" \
        -vf "format=$format,geq=g='$scale*(60+trunc(Y/2))':b='$scale*if(mod(X,2),176,80)':r='$scale*if(mod(X,2),80,176)',setparams=color_primaries=bt709:color_trc=bt709:colorspace=gbr:range=pc" \
        -pix_fmt "$format" "$@" -an "$path"
}

# One keyframe: each lossless one takes x264 about 180 KB.
h264_gbr() { rgb_pattern "$1" gbrp 1 -c:v libx264rgb -preset veryfast -qp 0 -g 60 -bf 2 -movflags +write_colr; }

hevc_rgb_pattern() {
    rgb_pattern "$1" "$2" "$3" -c:v libx265 -preset veryfast -tag:v hvc1 \
        -x265-params "log-level=error:keyint=15:bframes=2:lossless=1" -movflags +write_colr
}

hevc_gbr() { hevc_rgb_pattern "$1" gbrp 1; }
hevc10_gbr() { hevc_rgb_pattern "$1" gbrp10le 4; }
vp9_gbr_webm() { rgb_pattern "$1" gbrp 1 -c:v libvpx-vp9 -lossless 1 -g 15 -deadline good -cpu-used 4; }
vp9_10bit_gbr_webm() { rgb_pattern "$1" gbrp10le 4 -c:v libvpx-vp9 -lossless 1 -g 15 -deadline good -cpu-used 4; }

vp8_webm() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" -c:v libvpx -g 15 -b:v 300k -deadline good -cpu-used 4 -an "$1"
}

mpeg2_mkv() { ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" -c:v mpeg2video -g 15 -bf 2 -q:v 4 -an "$1"; }

mpeg4_mp4() { ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" -c:v mpeg4 -g 15 -bf 2 -q:v 4 -an "$1"; }

# prores_ks writes the colr box from the frame tags; ProRes has no inter frames.
prores_422hq() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=yuv422p10le,$TAG_BT709" -c:v prores_ks -profile:v hq -an "$1"
}

prores_4444() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=yuva444p10le,geq=lum='lum(X,Y)':cb='cb(X,Y)':cr='cr(X,Y)':a='if(lt(X,W/2),0,1023)',$TAG_BT709" \
        -c:v prores_ks -profile:v 4444 -an "$1"
}

# SRT cues from "start end text" lines (seconds), one per line.
srt() {
    local index=0 start end text
    while read -r start end text; do
        index=$((index + 1))
        printf '%d\n%s --> %s\n%s\n\n' "$index" "$(srt_time "$start")" "$(srt_time "$end")" "$text"
    done
}

srt_time() {
    printf '00:00:%02d,%03d' "${1%.*}" "$(( 10#${1#*.} * 100 ))"
}

h264_movtext() {
    local eng="$1.eng.srt" ger="$1.ger.srt"
    printf '0.2 0.6 First\n0.9 1.3 Second line\n1.5 1.9 Third\n' | srt >"$eng"
    printf '0.0 1.0 Erste\n1.0 2.0 Zweite\n' | srt >"$ger"
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" -i "$eng" -i "$ger" \
        -map 0 -map 1 -map 2 -map 3 -vf "$TAG_BT709" "${X264[@]}" "${AAC[@]}" -ac 2 -c:s mov_text \
        -metadata:s:s:0 language=eng -metadata:s:s:1 language=ger -disposition:s:0 default -disposition:s:1 0 \
        -movflags +faststart+write_colr "$1"
    rm -f "$eng" "$ger"
}

h264_movtext_titled() {
    ff -i "$out/h264-movtext.mp4" -map 0 -c copy -metadata:s:s:0 title=SDH -movflags +faststart "$1"
}

h264_chapters() {
    local chapters="$1.chapters.txt"
    printf ';FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1000\ntitle=One\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=1000\nEND=2000\ntitle=Two\n' >"$chapters"
    ff -i "$out/h264-aac.mp4" -i "$chapters" -map 0 -map_chapters 1 -c copy -movflags +faststart "$1"
    rm -f "$chapters"
}

hevc_bpyramid_pts_dts() {
    local tmp="$1.tmp.mp4"
    ff -f lavfi -i "color=size=320x180:rate=30:duration=$DURATION" \
        -vf "format=yuv420p,geq=lum='16+3*N':cb=128:cr=128,$TAG_BT709" -c:v libx265 -preset veryfast -tag:v hvc1 \
        -x265-params "log-level=error:keyint=30:min-keyint=30:bframes=4:b-adapt=0:b-pyramid=1:lossless=1" -an "$tmp"
    ff -i "$tmp" -c copy -bsf:v "setts=pts=DTS-STARTDTS:dts=DTS-STARTDTS" "$1"
    rm -f "$tmp"
}

# Field code (see usage): source frame N of the 59.94 fps fields or the 23.976 fps film.
readonly FIELD_CODE="geq=lum='if(lt(X,64)*lt(Y,32),16+8*mod(N,25),lum(X,Y))':cb='cb(X,Y)':cr='cr(X,Y)'"
readonly TAG_BT601="setparams=color_primaries=smpte170m:color_trc=smpte170m:colorspace=smpte170m:range=tv"
# +ildct makes x264 code MBAFF. x264 applies a frame's field order only from the next keyframe, so tff/bff set it
# up front. CRF 18 keeps each field's code within 2 of its value, also where a frame mixes two film frames.
interlaced_h264() {
    local output="$1" size="$2" rate="$3" duration="$4" filters="$5" order="$6"
    ff -f lavfi -i "testsrc2=size=$size:rate=$rate:duration=$duration" -vf "format=yuv420p,$FIELD_CODE,$filters" \
        -c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p -g 15 -bf 2 -crf 18 -flags +ilme+ildct \
        -x264-params "$order=1:pic-struct=1" -an -movflags +write_colr "$output"
}

h264_1080i_tff() {
    interlaced_h264 "$1" 1920x1080 60000/1001 1 "tinterlace=interleave_top,setfield=tff,$TAG_BT709" tff
}

h264_480i_bff() {
    interlaced_h264 "$1" 720x480 60000/1001 1 "tinterlace=interleave_bottom,setfield=bff,$TAG_BT601" bff
}

# telecine passes some frames through with the film frame's progressive flags.
h264_480i_telecine() {
    interlaced_h264 "$1" 720x480 24000/1001 "$DURATION" "telecine=first_field=top:pattern=23,setfield=tff,$TAG_BT601" tff
}

# Broadcast-like and short: CRF 26 still keeps each field's code within 1 of its value.
h264_1080i_tff_ts() {
    ff -f lavfi -i "testsrc2=size=1920x1080:rate=60000/1001:duration=0.4" \
        -vf "format=yuv420p,$FIELD_CODE,tinterlace=interleave_top,setfield=tff,$TAG_BT709" \
        -c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p -g 15 -bf 2 -crf 26 -flags +ilme+ildct \
        -x264-params "tff=1:pic-struct=1" -an -f mpegts "$1"
}

# The encoder takes the field order from the frames.
mpeg2_480i_tff() {
    ff -f lavfi -i "testsrc2=size=720x480:rate=60000/1001:duration=0.5" \
        -vf "format=yuv420p,$FIELD_CODE,tinterlace=interleave_top,setfield=tff,$TAG_BT601" \
        -c:v mpeg2video -g 15 -bf 2 -q:v 8 -flags +ilme+ildct -an "$1"
}

# Soft telecine takes the x264 CLI: libx264 in FFmpeg writes no per-frame pic_struct. Without B-frames, the raw
# stream's packets come in display order, so libavformat times them from the SPS and pic_struct (3:2).
soft_telecine_h264() {
    local stream="$1.264"
    ff -f lavfi -i "testsrc2=size=720x480:rate=24000/1001:duration=1" -vf "format=yuv420p,$FIELD_CODE" -f yuv4mpegpipe - |
        x264 --demuxer y4m --pulldown 32 --preset veryfast --keyint 15 --bframes 0 --crf 22 --range tv \
            --colorprim smpte170m --transfer smpte170m --colormatrix smpte170m --quiet -o "$stream" - 2>/dev/null
    ff -fflags +genpts -i "$stream" -c copy "${@:2}" "$1"
    rm -f "$stream"
}

h264_480i_soft_telecine_ts() { soft_telecine_h264 "$1" -f mpegts; }
h264_480i_soft_telecine_mp4() { soft_telecine_h264 "$1"; }

# With B-frames only x264 itself knows the times. It rounds them to whole frames of two fields (0, 2, 3, 4, 5, 7, ...),
# so setts puts each back on the field grid (0, 3, 5, 8, 10, 13, ... fields).
h264_480i_soft_telecine_bframes_mp4() {
    local stream="$1.mkv" fields="2*round(%s/2002)-between(mod(round(%s/2002),5),2,3)"
    ff -f lavfi -i "testsrc2=size=720x480:rate=24000/1001:duration=1" -vf "format=yuv420p,$FIELD_CODE" -f yuv4mpegpipe - |
        x264 --demuxer y4m --pulldown 32 --preset veryfast --keyint 15 --bframes 2 --b-adapt 0 --crf 22 --range tv \
            --colorprim smpte170m --transfer smpte170m --colormatrix smpte170m --quiet -o "$stream" - 2>/dev/null
    ff -i "$stream" -c copy \
        -bsf:v "setts=time_base=1/60000:prescale=1:pts='1001*(${fields//%s/PTS})':dts='1001*(${fields//%s/DTS})'" "$1"
    rm -f "$stream"
}

# prores_ks codes interlaced frames with +ildct and takes the field order from the frames.
prores_480i_bff() {
    ff -f lavfi -i "testsrc2=size=720x480:rate=60000/1001:duration=0.1" \
        -vf "format=yuv420p,$FIELD_CODE,tinterlace=interleave_bottom,setfield=bff,$TAG_BT601,format=yuv422p10le" \
        -c:v prores_ks -profile:v proxy -flags +ildct -an "$1"
}

# libvpx-vp9 makes alt-ref frames only in two-pass mode; each hidden one goes out in a superframe with a shown frame.
readonly VPX=(-c:v libvpx-vp9 -g 15 -auto-alt-ref 1 -lag-in-frames 16 -b:v 300k -deadline good -cpu-used 4)

vp9_first_pass() {
    ff -f lavfi -i "$VIDEO_SOURCE" "$@" "${VPX[@]}" -pass 1 -an -f null /dev/null
}

vp9_aac() {
    local log="$1.pass"
    vp9_first_pass -vf "$TAG_BT709" -pix_fmt yuv420p -passlogfile "$log"
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" -pix_fmt yuv420p "${VPX[@]}" -pass 2 -passlogfile "$log" "${AAC[@]}" -ac 2 -movflags +faststart "$1"
    rm -f "$log"-*.log
}

readonly VP9_PQ=(-vf "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv"
    -profile:v 2 -pix_fmt yuv420p10le)

vp9_10bit_pq() {
    local log="$1.pass"
    vp9_first_pass "${VP9_PQ[@]}" -passlogfile "$log"
    ff -f lavfi -i "$VIDEO_SOURCE" "${VP9_PQ[@]}" "${VPX[@]}" -pass 2 -passlogfile "$log" -an "$1"
    rm -f "$log"-*.log
}

h264_aac_mkv() { ff -i "$out/h264-aac.mp4" -map 0 -c copy "$1"; }
hevc10_aac_mkv() { ff -i "$out/hevc10-aac.mov" -map 0 -c copy "$1"; }
h264_rotate90_mkv() { ff -i "$out/h264-rotate90.mp4" -map 0 -c copy "$1"; }
h264_aac_ts() { ff -i "$out/h264-aac.mp4" -map 0 -c copy -f mpegts "$1"; }
hevc10_hdr10_m2ts() { ff -i "$out/hevc10-hdr10.mp4" -map 0 -c copy -f mpegts -mpegts_m2ts_mode 1 "$1"; }
h264_aac_m2ts() { ff -i "$out/h264-aac.mp4" -map 0 -c copy -f mpegts -mpegts_m2ts_mode 1 "$1"; }
h264_aac_latm_ts() { ff -i "$out/h264-aac.mp4" -map 0 -c copy -f mpegts -mpegts_flags latm "$1"; }

# The muxer assigns no PID to a data stream by itself.
# Writes the variants next to the multivariant playlist $1.
h264_aac_hls() {
    local dir
    dir="$(dirname "$1")"
    local hls=(-f hls -hls_time 0.5 -hls_playlist_type vod)
    ff -i "$out/h264-aac.mp4" -map 0 -c copy "${hls[@]}" -hls_segment_filename "$dir/ts%d.ts" "$dir/ts.m3u8"
    ff -i "$out/h264-aac.mp4" -map 0 -c copy "${hls[@]}" -hls_segment_type fmp4 -hls_fmp4_init_filename fmp4-init.mp4 \
        -hls_segment_filename "$dir/fmp4%d.m4s" "$dir/fmp4.m3u8"
    ff -f lavfi -i "testsrc2=size=640x360:rate=30:duration=$DURATION" \
        -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" "${X264[@]}" "${AAC[@]}" -ac 2 "${hls[@]}" -hls_segment_filename "$dir/high%d.ts" "$dir/high.m3u8"
    cat >"$1" <<'M3U8'
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=320x180,CODECS="avc1.64000d,mp4a.40.2"
ts.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.64001e,mp4a.40.2"
high.m3u8
M3U8
}

# One file per playlist, with byte ranges.
h264_aac_hls_single_ts() {
    ff -i "$out/h264-aac.mp4" -map 0 -c copy -f hls -hls_time 0.5 -hls_playlist_type vod -hls_flags single_file \
        -hls_segment_filename "$(dirname "$1")/single.ts" "$1"
}

h264_aac_hls_single_fmp4() {
    ff -i "$out/h264-aac.mp4" -map 0 -c copy -f hls -hls_time 0.5 -hls_playlist_type vod -hls_flags single_file \
        -hls_segment_type fmp4 -hls_segment_filename "$(dirname "$1")/single.mp4" "$1"
}

h264_aac_hls_subtitles() {
    local dir
    dir="$(dirname "$1")"
    cat >"$dir/subs0.vtt" <<'VTT'
WEBVTT
X-TIMESTAMP-MAP=MPEGTS:126000,LOCAL:00:00:00.000

00:00:00.200 --> 00:00:00.800
First

00:00:01.100 --> 00:00:01.600
Second
VTT
    printf '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:2.0,\nsubs0.vtt\n#EXT-X-ENDLIST\n' >"$dir/subs.m3u8"
    cat >"$1" <<'M3U8'
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="subs.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=320x180,SUBTITLES="subs"
ts.m3u8
M3U8
}

h264_private_data_m2ts() {
    local data="$1.data.bin"
    printf 'Flow private data. %.0s' {1..2000} >"$data"
    ff -i "$out/h264-aac.mp4" -f data -i "$data" -map 0:v -map 1 -c copy -streamid 1:0x1100 \
        -f mpegts -mpegts_m2ts_mode 1 "$1"
    rm -f "$data"
}
mpeg2_ts() { ff -i "$out/mpeg2.mkv" -map 0 -c copy -f mpegts "$1"; }

# The size makes the demuxer search between the positions it samples while opening.
h264_aac_discontinuity() {
    local segment="$1.segment.ts" wrapping="$1.wrapping.ts"
    ff -f lavfi -i "$VIDEO_SOURCE,noise=alls=100:allf=t" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" "${X264[@]}" -b:v 12M -maxrate 12M -bufsize 6M "${AAC[@]}" -ac 2 -f mpegts "$segment"
    # 2^33 / 90 kHz is 95443.72 s; the segment starts at 1.4 s.
    ff -i "$segment" -map 0 -c copy -f mpegts -output_ts_offset 95441.8 "$wrapping"
    cat "$segment" "$segment" "$wrapping" >"$1"
    rm -f "$segment" "$wrapping"
}
h264_aac_flv() { ff -i "$out/h264-aac.mp4" -map 0 -c copy "$1"; }

# Encoded here: remuxing an MP4 to AVI writes its 1/600 time base as the frame rate.
h264_mp3_avi() {
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" "${X264[@]}" -c:a libmp3lame -b:a 128k -ac 2 "$1"
}

# libvpx keeps no aspect ratio; the muxer writes the 4:3 pixels as DisplayWidth 427 over 320.
vp9_opus_webm() {
    local log="$1.pass"
    vp9_first_pass -vf "$TAG_BT709,setsar=4/3" -pix_fmt yuv420p -passlogfile "$log"
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709,setsar=4/3" -pix_fmt yuv420p "${VPX[@]}" -pass 2 -passlogfile "$log" -c:a libopus -b:a 64k -ac 2 "$1"
    rm -f "$log"-*.log
}

# The decoder hands the HDR10 SEI to the encoder as side data, which the muxer writes as Colour elements; VP9 has no SEI.
vp9_10bit_hdr10_webm() {
    ff -i "$out/hevc10-hdr10.mp4" -c:v libvpx-vp9 -profile:v 2 -pix_fmt yuv420p10le -g 15 -b:v 300k -deadline good \
        -cpu-used 4 -an "$1"
}

# A small OFL font, so the attachment stays a few KB.
readonly ATTACHED_FONT=/System/Library/Fonts/Supplemental/NotoSansLycian-Regular.ttf

h264_subtitles_mkv() {
    local ass="$1.ass" ger="$1.ger.srt" fre="$1.fre.vtt"
    cat >"$ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 320
PlayResY: 180

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Noto Sans Lycian,16,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:00.20,0:00:00.60,Default,,0,0,0,,First
Dialogue: 0,0:00:00.90,0:00:01.30,Default,,0,0,0,,{\i1}Second{\i0} line
Dialogue: 0,0:00:01.50,0:00:01.90,Default,,0,0,0,,Third
ASS
    printf '0.0 1.0 Erste\n1.0 2.0 Zweite\n' | srt >"$ger"
    printf 'WEBVTT\n\n00:00:00.300 --> 00:00:00.800\nPremier\n\n00:00:01.100 --> 00:00:01.600\nDeuxième\n' >"$fre"
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" -i "$ass" -i "$ger" \
        -i "$fre" -map 0 -map 1 -map 2 -map 3 -map 4 -vf "$TAG_BT709" "${X264[@]}" "${AAC[@]}" -ac 2 -c:s copy \
        -metadata:s:s:0 language=eng -metadata:s:s:1 language=ger -metadata:s:s:2 language=fre \
        -disposition:s:0 default -disposition:s:1 0 -disposition:s:2 0 \
        -attach "$ATTACHED_FONT" -metadata:s:t mimetype=application/x-truetype-font "$1"
    rm -f "$ass" "$ger" "$fre"
}

audio_only() {
    ff -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" -ac 2 -vn "$@"
}

# FFmpeg's own Vorbis encoder is experimental but enough for a test clip.
vorbis_audio_only() { audio_only -c:a vorbis -strict experimental "$1"; }
flac_audio_only() { audio_only -c:a flac "$1"; }
mp3_audio_only() { audio_only -c:a libmp3lame -b:a 128k "$1"; }
pcm_audio_only() { audio_only -c:a pcm_s16le "$1"; }
aac_audio_only() { audio_only "${AAC[@]}" "$1"; }
aac_he_vbr() {
    ff -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -f lavfi -i "anoisesrc=sample_rate=48000:duration=$DURATION:amplitude=0.3:seed=1" -filter_complex amix -ac 2 \
        -c:a aac_at -profile:a 4 -aac_at_mode vbr -q:a 6 "$1"
}

surround_only() {
    ff -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" -af "pan=5.1|FC=c0" -vn "$@"
}

# FFmpeg's DTS and TrueHD encoders are experimental but enough for a test clip.
ac3_51() { surround_only -c:a ac3 -b:a 192k "$1"; }
eac3_51() { surround_only -c:a eac3 -b:a 192k "$1"; }
dts_51() { surround_only -c:a dca -strict experimental "$1"; }
truehd_51() { surround_only -c:a truehd -strict experimental "$1"; }
pcm_bluray_51() { surround_only -c:a pcm_bluray -f mpegts -mpegts_m2ts_mode 1 "$1"; }
pcm_bluray_51_loud() {
    ff -f lavfi -i "aevalsrc=0.9*sin(440*2*PI*t):s=48000:d=1" -af "pan=5.1|FL=c0|FR=c0|FC=c0|BL=c0|BR=c0" -vn \
        -c:a pcm_bluray -f mpegts -mpegts_m2ts_mode 1 "$1"
}

# SVT-AV1 hides frames it shows later (show_existing_frame); its banner goes to stderr unless SVT_LOG is low.
export SVT_LOG=1
readonly SVT_AV1=(-c:v libsvtav1 -preset 8 -crf 40 -g 15)

# No colr box (write_colr): color comes from the sequence header only.
av1_aac() {
    ff -f lavfi -i "$VIDEO_SOURCE" -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=$DURATION" \
        -vf "$TAG_BT709" -pix_fmt yuv420p "${SVT_AV1[@]}" "${AAC[@]}" -ac 2 -movflags +faststart "$1"
}

# The HDR10 values of hevc10-hdr10.mp4, as SVT-AV1's metadata OBUs; the muxer sees no side data, so Matroska's Colour
# has no MasteringMetadata.
av1_10bit_hdr10_mkv() {
    ff -f lavfi -i "$VIDEO_SOURCE" \
        -vf "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv" \
        "${SVT_AV1[@]}" -svtav1-params \
        "mastering-display=G(0.265,0.69)B(0.15,0.06)R(0.68,0.32)WP(0.3127,0.329)L(1000,0.0001):content-light=1000,400" \
        -an "$1"
}

av1_grain_webm() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "$TAG_BT709" -pix_fmt yuv420p "${SVT_AV1[@]}" -svtav1-params film-grain=8 -an "$1"
}

# aomenc reads the chroma pattern (or luma) as y4m; AV1 has no 4:4:4 or 4:2:2 in SVT-AV1.
readonly AOMENC=(--ivf --passes=1 --cpu-used=8 --kf-max-dist=15 --threads=4 --quiet --color-primaries=bt709
    --transfer-characteristics=bt709 --matrix-coefficients=bt709)

y4m_chroma_pattern() {
    local format="$1" scale="$2"
    ff -f lavfi -i "color=size=320x180:rate=30:duration=$DURATION" \
        -vf "format=$format,geq=lum='$scale*(60+trunc(Y/2))':cb='$scale*if(mod(X,2),176,80)':cr='$scale*if(mod(X,2),80,176)'" \
        -pix_fmt "$format" -strict -1 -f yuv4mpegpipe -
}

av1_yuv444_ivf() { y4m_chroma_pattern yuv444p 1 | aomenc "${AOMENC[@]}" --lossless=1 --profile=1 --i444 -o "$1" -; }

av1_12bit_ivf() {
    y4m_chroma_pattern yuv420p12le 16 \
        | aomenc "${AOMENC[@]}" --lossless=1 --profile=2 --i420 --bit-depth=12 --input-bit-depth=12 -o "$1" -
}

# y4m has no RGB: the RGB pattern is the 4:4:4 chroma pattern, which the identity matrix reads as G, B, R.
av1_gbr_ivf() {
    y4m_chroma_pattern yuv444p 1 | aomenc "${AOMENC[@]}" --transfer-characteristics=srgb --matrix-coefficients=identity \
        --lossless=1 --profile=1 --i444 -o "$1" -
}

av1_10bit_yuv422_ivf() {
    y4m_chroma_pattern yuv422p10le 4 \
        | aomenc "${AOMENC[@]}" --lossless=1 --profile=2 --i422 --bit-depth=10 --input-bit-depth=10 -o "$1" -
}

av1_gray_ivf() {
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=gray,format=yuv420p" -strict -1 -f yuv4mpegpipe - \
        | aomenc "${AOMENC[@]}" --end-usage=q --cq-level=30 --monochrome -o "$1" -
}

av1_10bit_gray_mp4() {
    local tmp="$1.tmp.ivf"
    ff -f lavfi -i "$VIDEO_SOURCE" -vf "format=gray10le,format=yuv420p10le" -strict -1 -f yuv4mpegpipe - \
        | aomenc "${AOMENC[@]}" --end-usage=q --cq-level=30 --monochrome --bit-depth=10 --input-bit-depth=10 -o "$tmp" -
    ff -i "$tmp" -c copy "$1"
    rm -f "$tmp"
}

av1_gray_mp4() { ff -i "$out/av1-gray.ivf" -c copy "$1"; }
av1_10bit_gray_ivf() { ff -i "$out/av1-10bit-gray.mp4" -c copy "$1"; }
# Matroska times in milliseconds; MP4 at 1/30 s rounds them back to the frames.
av1_10bit_hdr10_mp4() { ff -i "$out/av1-10bit-hdr10.mkv" -c copy -video_track_timescale 30 "$1"; }
av1_yuv444_mkv() { ff -i "$out/av1-yuv444.ivf" -c copy "$1"; }
av1_ivf() { ff -i "$out/av1-aac.mp4" -map 0:v -c copy "$1"; }
av1_10bit_hdr10_ivf() { ff -i "$out/av1-10bit-hdr10.mkv" -map 0:v -c copy "$1"; }
av1_grain_ivf() { ff -i "$out/av1-grain.webm" -map 0:v -c copy "$1"; }

# Temporal noise defeats motion compensation, so the encoder spends the whole bitrate.
readonly NOISE="noise=alls=8:allf=t"

bench_audio() {
    echo "sine=frequency=440:sample_rate=48000:duration=$1"
}

# 23.976 fps on a 60 Hz display needs 3:2 cadence; GOPs up to 10 s make exact seeks decode like a film encode.
bench_1080p24_h264() {
    ff -f lavfi -i "testsrc2=size=1920x1080:rate=24000/1001:duration=30" -f lavfi -i "$(bench_audio 30)" \
        -vf "$NOISE,$TAG_BT709" -c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p -g 240 -bf 2 \
        -b:v 8M -maxrate 10M -bufsize 16M -c:a aac -b:a 128k -ac 2 -movflags +faststart+write_colr "$1"
}

# 119.88 fps on a 120 Hz display: 1 refresh per frame, where the audio clock repeats one every ~8 s. Generated for its
# whole length, not looped: loop points jump the audio timestamps, which faults display-resample.
bench_1080p120_h264() {
    ff -f lavfi -i "testsrc2=size=1920x1080:rate=120000/1001:duration=30" -f lavfi -i "$(bench_audio 30)" \
        -vf "$NOISE,$TAG_BT709" -c:v libx264 -preset veryfast -profile:v high -pix_fmt yuv420p -g 1200 -bf 2 \
        -b:v 16M -maxrate 20M -bufsize 32M -c:a aac -b:a 128k -ac 2 -movflags +faststart+write_colr "$1"
}

bench_2160p60_hevc10_hdr10() {
    local x265="log-level=error:keyint=120:bframes=3:bitrate=25000:vbv-maxrate=30000:vbv-bufsize=60000"
    x265+=":$X265_HDR10"
    ff -f lavfi -i "testsrc2=size=3840x2160:rate=60:duration=20" -f lavfi -i "$(bench_audio 20)" \
        -vf "$NOISE,format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv" \
        -c:v libx265 -preset veryfast -profile:v main10 -tag:v hvc1 -x265-params "$x265" \
        -c:a aac -b:a 128k -ac 2 -movflags +faststart+write_colr "$1"
}

# The film clip with subtitles that change every 2 s, so the measured window draws and composites several.
bench_1080p24_h264_subtitles() {
    local srt="$1.srt" i
    for i in $(seq 0 14); do
        echo "$((2 * i)).5 $((2 * i + 2)).0 Cue $((i + 1)): the quick brown fox jumps over the lazy dog"
    done | srt >"$srt"
    ff -i "$out/bench-1080p24-h264.mp4" -i "$srt" -map 0 -map 1 -c copy -c:s mov_text \
        -metadata:s:s:0 language=eng -disposition:s:0 default -movflags +faststart+write_colr "$1"
    rm -f "$srt"
}

# The same cues as an ASS track (FFmpeg's ASS encoder writes its default script header) in Matroska.
bench_1080p24_h264_ass() {
    local srt="$1.srt" i
    for i in $(seq 0 14); do
        echo "$((2 * i)).5 $((2 * i + 2)).0 Cue $((i + 1)): the quick brown fox jumps over the lazy dog"
    done | srt >"$srt"
    ff -i "$out/bench-1080p24-h264.mp4" -i "$srt" -map 0 -map 1 -c copy -c:s ass \
        -metadata:s:s:0 language=eng -disposition:s:0 default "$1"
    rm -f "$srt"
}

h264_aac_ts_bench() { ff -i "$out/bench-1080p24-h264.mp4" -map 0 -c copy -f mpegts "$1"; }

# A distinct tone per channel, so the downmix mixes them all.
bench_1080p24_h264_ac3() {
    local tones="0.125*sin(440*2*PI*t)|0.125*sin(550*2*PI*t)|0.125*sin(660*2*PI*t)|0.125*sin(110*2*PI*t)"
    tones+="|0.125*sin(770*2*PI*t)|0.125*sin(880*2*PI*t)"
    ff -i "$out/bench-1080p24-h264.mp4" -f lavfi -i "aevalsrc=$tones:s=48000:d=30:c=5.1(side)" -map 0:v -map 1:a \
        -c:v copy -c:a ac3 -b:a 448k -movflags +faststart "$1"
}

# The film clip's content and audio; SVT-AV1 at about half H.264's bitrate, as AV1 encodes are.
bench_1080p24_av1() {
    local path="$1"
    shift
    ff -f lavfi -i "testsrc2=size=1920x1080:rate=24000/1001:duration=30" -i "$out/bench-1080p24-h264.mp4" \
        -map 0:v -map 1:a -vf "$NOISE,$TAG_BT709" -pix_fmt yuv420p -c:v libsvtav1 -preset 8 -g 240 -b:v 4M "$@" \
        -c:a copy -movflags +faststart+write_colr "$path"
}

bench_1080p24_av1_grain() { bench_1080p24_av1 "$1" -svtav1-params film-grain=8; }

# ProRes is intra-only, so noise costs every frame alike.
bench_1080p24_prores() {
    ff -f lavfi -i "testsrc2=size=1920x1080:rate=24000/1001:duration=15" -f lavfi -i "$(bench_audio 15)" \
        -vf "$NOISE,format=yuv422p10le,$TAG_BT709" -c:v prores_ks -profile:v proxy \
        -c:a aac -b:a 128k -ac 2 -movflags +faststart "$1"
}

if [[ $bench == true ]]; then
    fixture bench-1080p24-h264.mp4 bench_1080p24_h264
    fixture bench-2160p60-hevc10-hdr10.mp4 bench_2160p60_hevc10_hdr10
    fixture bench-1080p120-h264.mp4 bench_1080p120_h264
    fixture bench-1080p24-h264-subtitles.mp4 bench_1080p24_h264_subtitles
    fixture bench-1080p24-prores.mov bench_1080p24_prores
    fixture bench-1080p24-h264-ass.mkv bench_1080p24_h264_ass
    fixture bench-1080p24-h264.ts h264_aac_ts_bench
    fixture bench-1080p24-h264-ac3.mp4 bench_1080p24_h264_ac3
    fixture bench-1080p24-av1.mp4 bench_1080p24_av1
    fixture bench-1080p24-av1-grain.mp4 bench_1080p24_av1_grain
    exit 0
fi

fixture h264-aac.mp4 h264_aac
fixture hevc10-aac.mov hevc10_aac
fixture hevc10-hdr10.mp4 hevc10_hdr10
fixture h264-rotate90.mp4 h264_rotate90
fixture h264-video-only.mp4 h264_video_only
fixture alac-audio-only.m4a alac_audio_only
fixture h264-sar.mp4 h264_sar
fixture h264-gray.mp4 h264_gray
fixture h264-movtext.mp4 h264_movtext
fixture hevc-gray.mp4 hevc_gray
fixture hevc10-gray.mp4 hevc10_gray
fixture hevc-yuv422.mp4 hevc_yuv422
fixture hevc10-yuv422.mp4 hevc10_yuv422
fixture hevc-yuv444.mp4 hevc_yuv444
fixture prores-422hq.mov prores_422hq
fixture prores-4444.mov prores_4444
fixture hevc10-yuv444.mp4 hevc10_yuv444
fixture hevc12-yuv422.mp4 hevc12_yuv422
fixture h264-10bit-yuv422.mp4 h264_10bit_yuv422
fixture vp9-yuv444.webm vp9_yuv444_webm
fixture h264-gbr.mp4 h264_gbr
fixture hevc-gbr.mp4 hevc_gbr
fixture hevc10-gbr.mp4 hevc10_gbr
fixture vp9-gbr.webm vp9_gbr_webm
fixture vp9-10bit-gbr.webm vp9_10bit_gbr_webm
fixture vp8.webm vp8_webm
fixture mpeg2.mkv mpeg2_mkv
fixture mpeg4.mp4 mpeg4_mp4
fixture h264-movtext-titled.mp4 h264_movtext_titled
fixture h264-chapters.mp4 h264_chapters
fixture hevc-bpyramid-pts-dts.mp4 hevc_bpyramid_pts_dts
fixture h264-1080i-tff.mp4 h264_1080i_tff
fixture h264-480i-bff.mp4 h264_480i_bff
fixture h264-480i-telecine.mp4 h264_480i_telecine
fixture h264-1080i-tff.ts h264_1080i_tff_ts
fixture mpeg2-480i-tff.mkv mpeg2_480i_tff
fixture h264-480i-soft-telecine.ts h264_480i_soft_telecine_ts
fixture h264-480i-soft-telecine.mp4 h264_480i_soft_telecine_mp4
fixture h264-480i-soft-telecine-bframes.mp4 h264_480i_soft_telecine_bframes_mp4
fixture prores-480i-bff.mov prores_480i_bff
fixture vp9-aac.mp4 vp9_aac
fixture vp9-10bit-pq.mp4 vp9_10bit_pq
fixture h264-aac.mkv h264_aac_mkv
fixture hevc10-aac.mkv hevc10_aac_mkv
fixture h264-rotate90.mkv h264_rotate90_mkv
fixture vp9-opus.webm vp9_opus_webm
fixture vp9-10bit-hdr10.webm vp9_10bit_hdr10_webm
fixture h264-subtitles.mkv h264_subtitles_mkv
fixture h264-aac.ts h264_aac_ts
fixture hevc10-hdr10.m2ts hevc10_hdr10_m2ts
fixture h264-aac.m2ts h264_aac_m2ts
fixture h264-aac-latm.ts h264_aac_latm_ts
fixture h264-private-data.m2ts h264_private_data_m2ts
fixture mpeg2.ts mpeg2_ts
fixture h264-aac-discontinuity.ts h264_aac_discontinuity
mkdir -p "$out/hls"
fixture hls/multivariant.m3u8 h264_aac_hls
fixture hls/multivariant-subtitles.m3u8 h264_aac_hls_subtitles
fixture hls/single-ts.m3u8 h264_aac_hls_single_ts
fixture hls/single-fmp4.m3u8 h264_aac_hls_single_fmp4
fixture h264-mp3.avi h264_mp3_avi
fixture h264-aac.flv h264_aac_flv
fixture vorbis-audio-only.ogg vorbis_audio_only
fixture flac-audio-only.flac flac_audio_only
fixture mp3-audio-only.mp3 mp3_audio_only
fixture aac-audio-only.aac aac_audio_only
fixture aac-he-vbr.aac aac_he_vbr
fixture pcm-audio-only.wav pcm_audio_only
fixture ac3-51.mp4 ac3_51
fixture ac3-51.ts ac3_51
fixture eac3-51.mkv eac3_51
fixture dts-51.mkv dts_51
fixture truehd-51.mkv truehd_51
fixture pcm-bluray-51.m2ts pcm_bluray_51
fixture pcm-bluray-51-loud.m2ts pcm_bluray_51_loud
fixture av1-aac.mp4 av1_aac
fixture av1-10bit-hdr10.mkv av1_10bit_hdr10_mkv
fixture av1-grain.webm av1_grain_webm
fixture av1-yuv444.ivf av1_yuv444_ivf
fixture av1-yuv444.mkv av1_yuv444_mkv
fixture av1-10bit-yuv422.ivf av1_10bit_yuv422_ivf
fixture av1-gbr.ivf av1_gbr_ivf
fixture av1-gray.ivf av1_gray_ivf
fixture av1-gray.mp4 av1_gray_mp4
fixture av1-10bit-hdr10.mp4 av1_10bit_hdr10_mp4
fixture av1-10bit-gray.mp4 av1_10bit_gray_mp4
fixture av1-10bit-gray.ivf av1_10bit_gray_ivf
fixture av1-12bit.ivf av1_12bit_ivf
fixture av1.ivf av1_ivf
fixture av1-10bit-hdr10.ivf av1_10bit_hdr10_ivf
fixture av1-grain.ivf av1_grain_ivf
