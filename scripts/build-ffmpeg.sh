#!/usr/bin/env bash
# Builds FFmpeg as dynamic XCFrameworks in Vendor/ (LGPL; see THIRD_PARTY_NOTICES.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-ffmpeg.sh [--clean]

Builds pinned FFmpeg (LGPL-2.1-or-later, arm64, macOS 26+) as dynamic frameworks:
  Vendor/<lib>.xcframework        libavutil, libswresample, libavcodec, libavformat
  Vendor/Licenses/FFmpeg/         COPYING.LGPLv2.1, LICENSE.md
  Vendor/.work/ffmpeg-<ver>.tar.xz              verified source tarball
  Vendor/.work/ffmpeg-<ver>/BUILD_CONFIG.txt    configure arguments and toolchain

Applies scripts/ffmpeg-hls.patch to the source. Exports only the symbols in scripts/ffmpeg-symbols.txt and those the
libraries import from each other.

Skips the build when outputs match this script, the patch, the symbol list, and toolchain.

Options:
  --clean     Remove previous outputs and rebuild
  -h, --help  Show this help

Requires: Xcode, curl, shasum.
USAGE
}

readonly FFMPEG_VERSION=9.0.3
readonly FFMPEG_SHA256=ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da
readonly FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
readonly MACOS_MIN=26.0
readonly ARCH=arm64
# Dependency order.
readonly LIBS=(libavutil libswresample libavcodec libavformat)
# Headers for disabled features or other platforms; they would break `import` or fail to link.
DROP_HEADERS=(
    libavutil/hwcontext_{amf,cuda,d3d11va,d3d12va,drm,dxva2,mediacodec,oh,opencl,qsv,vaapi,vdpau,videotoolbox,vulkan}.h
    libavcodec/{d3d11va,dxva2,jni,mediacodec,qsv,vdpau,videotoolbox}.h
)
# Separately: bash 3.2 (the runner's bash) rejects brace expansion in a readonly array assignment.
readonly DROP_HEADERS

# shellcheck source=scripts/lib/vendor.sh
source "$(dirname "$0")/lib/vendor.sh"
start_build "$@"

src="$work/ffmpeg-$FFMPEG_VERSION"
build="$work/ffmpeg-$FFMPEG_VERSION-build"
stage="$work/ffmpeg-$FFMPEG_VERSION-stage"
frameworks="$work/ffmpeg-$FFMPEG_VERSION-frameworks"
licenses="$vendor/Licenses/FFmpeg"
stamp="$work/ffmpeg.stamp"
symbols="$root/scripts/ffmpeg-symbols.txt"
# hls.c accepts URLs whose protocol is not built in when FlowFFmpeg's io_open opens them (THIRD_PARTY_NOTICES.md).
hls_patch="$root/scripts/ffmpeg-hls.patch"
key="$(stamp_key cat "$symbols" "$hls_patch")"

outputs_exist() {
    local lib
    for lib in "${LIBS[@]}"; do
        [[ -d "$vendor/$lib.xcframework" ]] || return 1
    done
    [[ -f "$licenses/COPYING.LGPLv2.1" && -f "$src/BUILD_CONFIG.txt" ]]
}

clean_paths=("$src" "$build" "$stage" "$frameworks" "$licenses")
for lib in "${LIBS[@]}"; do clean_paths+=("$vendor/$lib.xcframework"); done
skip_if_built "FFmpeg $FFMPEG_VERSION is" "${clean_paths[@]}"

# Source: kept in Vendor/.work/ for LGPL source distribution.
fetch "ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_URL" "$FFMPEG_SHA256"
patch -d "$src" -p1 --forward --batch --silent <"$hls_patch" \
    || die "scripts/ffmpeg-hls.patch does not apply to FFmpeg $FFMPEG_VERSION; update it for the new hls.c"
rm -rf "$build" "$stage" "$frameworks"

flags="-arch $ARCH -mmacosx-version-min=$MACOS_MIN"
config=(
    # avcodec_configuration() embeds these; keep machine paths out (staged via DESTDIR, SDK via SDKROOT).
    --prefix=/
    --install-name-dir=@rpath
    --arch="$ARCH" --target-os=darwin --cc="xcrun clang" --host-cc="xcrun clang"
    --extra-cflags="$flags"
    # Room for install_name_tool; configure links CoreFoundation/CoreMedia/CoreVideo/zlib into every library.
    --extra-ldflags="$flags -Wl,-headerpad_max_install_names -Wl,-dead_strip_dylibs -Wl,-dead_strip"
    --enable-shared --disable-static --enable-pic
    --disable-debug --enable-optimizations --enable-stripping
    # -O2 instead of the default -O3: libavcodec 0.77 MB smaller, same decode time. -Os and --enable-small double the
    # software HEVC decode time.
    --optflags=-O2
    # LGPL-2.1-or-later only (THIRD_PARTY_NOTICES.md).
    --disable-gpl --disable-nonfree --disable-version3
    --disable-programs --disable-doc
    --disable-avdevice --disable-avfilter --disable-swscale
    --enable-avformat --enable-avcodec --enable-swresample
    # Components are opt-in. Protocols stay off: FlowFFmpeg feeds I/O through a custom AVIOContext.
    --disable-everything --disable-network
    # Only system libraries; zlib for compressed moov atoms.
    --disable-autodetect --enable-zlib
    # MP4/MOV, Matroska (also WebM), MPEG-TS (also M2TS), AVI, FLV, and audio files (docs/codecs.md#containers). FlowFFmpeg
    # makes the avcC / hvcC records MPEG-TS and AVI lack (docs/architecture/modules.md#ffmpeg). aac only for mpegts to
    # identify ADTS AAC in a private stream (type 0x06, as FFmpeg's M2TS muxer writes it); FlowFFmpeg opens no .aac file.
    # hls opens playlists and segments through FlowFFmpeg's io_open (scripts/ffmpeg-hls.patch); it selects the ac3 and
    # eac3 demuxers for raw audio segments, and fails to open a multivariant playlist with subtitles without webvtt.
    "--enable-demuxer=mov,matroska,mpegts,avi,flv,ogg,wav,mp3,flac,aac,hls,webvtt"
    # IEC 61937 bursts for passthrough (PLAY-16), written through a custom AVIOContext.
    "--enable-muxer=spdif"
    # Access unit splitting, keyframes, and packet durations: MPEG-TS splits every elementary stream, AVI and FLV parse
    # video headers, mov and matroska parse MP3 and TrueHD fully and the headers of the others. mlp covers TrueHD, ac3
    # covers E-AC-3.
    "--enable-parser=h264,hevc,mpegvideo,mpeg4video,aac,mpegaudio,opus,flac,vorbis,ac3,dca,mlp"
    # Video in software, behind VideoToolbox (docs/codecs.md#video): what it lacks (VP8, MPEG-1/2, MPEG-4 Part 2, H.264
    # High 10 and 4:2:2 / 4:4:4, VP9 profiles 1 and 3) and a fallback when it fails. The vp9 decoder pulls in its parser.
    "--enable-decoder=h264,hevc,vp9,vp8,mpeg1video,mpeg2video,mpeg4"
    # Float decoders (aac, mp3float) match AVAudioEngine. aac_latm for MPEG-TS stream type 0x11 (DVB, ISDB-Tb): without
    # the loas demuxer libavformat names it so, and without its parser a packet is a whole PES, which the decoder reads
    # frame by frame.
    "--enable-decoder=aac,aac_latm,alac,mp3float,flac,opus,vorbis"
    # Surround formats, decoded to PCM (also the fallback when passthrough is off or unavailable). Codec patents are not
    # covered by the LGPL (THIRD_PARTY_NOTICES.md).
    "--enable-decoder=ac3,eac3,dca,truehd"
    "--enable-decoder=pcm_u8,pcm_s8,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be"
    "--enable-decoder=pcm_f32le,pcm_f32be,pcm_f64le,pcm_f64be"
    # Blu-ray LPCM (HDMV type 0x80 in M2TS).
    "--enable-decoder=pcm_bluray"
    # Text subtitles to ASS events: MP4 timed text (tx3g), ASS / SSA, SubRip, and WebVTT. The decoders named ssa and srt
    # are aliases of ass and subrip.
    "--enable-decoder=movtext,ass,subrip,webvtt"
)

mkdir -p "$build"
(cd "$build" && "$src/configure" "${config[@]}") >"$build/configure.out" 2>&1 \
    || { tail -n 30 "$build/ffbuild/config.log" >&2; die "configure failed"; }

for flag in GPL NONFREE VERSION3; do
    grep -qx "#define CONFIG_$flag 0" "$build/config.h" || die "CONFIG_$flag is enabled"
done

run_logged "$build/make.out" "make failed" make -C "$build" -j"$(sysctl -n hw.ncpu)"

# Narrows each lib<name>.ver (upstream: every av_* / avpriv_* symbol) to what Flow and the other libraries use, so
# -dead_strip drops the rest. The libraries are removed to relink: make's timestamps have 1 s resolution. A
# replacement library built with the upstream exports is a superset, so it still loads (THIRD_PARTY_NOTICES.md).
wanted="$build/wanted-symbols.txt"
{
    grep -v -e '^#' -e '^$' "$symbols"
    for lib in "${LIBS[@]}"; do nm -u "$build/$lib/$lib.dylib"; done
} | LC_ALL=C sort -u >"$wanted"
exported() { nm -gU "$build/$1/$1.dylib" | awk '{ print $NF }' | LC_ALL=C sort -u; }
missing="$(
    grep -v -e '^#' -e '^$' "$symbols" | LC_ALL=C sort -u \
        | LC_ALL=C comm -23 - <(for lib in "${LIBS[@]}"; do exported "$lib"; done | LC_ALL=C sort -u)
)"
[[ -z $missing ]] || die "not exported by FFmpeg (scripts/ffmpeg-symbols.txt): $(tr '\n' ' ' <<<"$missing")"
for lib in "${LIBS[@]}"; do
    exported "$lib" | LC_ALL=C comm -12 - "$wanted" >"$build/$lib/$lib.ver"
    rm -f "$build/$lib/$lib".*.dylib
done
run_logged "$build/make.out" "relink failed" make -C "$build" -j"$(sysctl -n hw.ncpu)"
run_logged "$build/make.out" "make install failed" make -C "$build" install DESTDIR="$stage"

# macOS frameworks must be versioned bundles; install names follow Xcode's Versions/A layout.
make_framework() {
    local name=$1 fw="$frameworks/$1.framework" version bin dep dep_name h
    local -a changes=()
    version="$(sed -n 's/^Version: //p' "$stage/lib/pkgconfig/$name.pc")"
    bin="$fw/Versions/A/$name"

    mkdir -p "$fw/Versions/A/Headers" "$fw/Versions/A/Modules" "$fw/Versions/A/Resources"
    cp -L "$stage/lib/$name.dylib" "$bin"
    cp -R "$stage/include/$name/" "$fw/Versions/A/Headers/"
    for h in "${DROP_HEADERS[@]}"; do
        [[ $h == "$name"/* ]] && rm -f "$fw/Versions/A/Headers/${h#*/}"
    done

    while read -r dep; do
        dep_name="${dep#@rpath/}"
        dep_name="${dep_name%%.*}"
        changes+=(-change "$dep" "@rpath/$dep_name.framework/Versions/A/$dep_name")
    done < <(otool -L "$bin" | awk 'NR > 1 { print $1 }' | grep -E '^@rpath/lib[a-z]+\.[0-9]+\.dylib$' || true)
    install_name_tool -id "@rpath/$name.framework/Versions/A/$name" "${changes[@]}" "$bin"
    strip -x -S "$bin"

    # Upstream headers include siblings as "libavutil/x.h"; framework names equal to the
    # directory names let clang resolve them through -F without rewriting headers.
    {
        echo "framework module $name [system] {"
        (cd "$fw/Versions/A/Headers" && find . -name '*.h' | sed 's|^\./||' | LC_ALL=C sort) \
            | sed 's/.*/    header "&"/'
        echo "    export *"
        echo "}"
    } >"$fw/Versions/A/Modules/module.modulemap"

    cat >"$fw/Versions/A/Resources/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$name</string>
    <key>CFBundleIdentifier</key>
    <string>org.ffmpeg.$name</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$name</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>$FFMPEG_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$version</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>MacOSX</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>$MACOS_MIN</string>
    <key>MinimumOSVersion</key>
    <string>$MACOS_MIN</string>
</dict>
</plist>
PLIST
    plutil -lint -s "$fw/Versions/A/Resources/Info.plist"

    ln -s A "$fw/Versions/Current"
    for link in "$name" Headers Modules Resources; do
        ln -s "Versions/Current/$link" "$fw/$link"
    done
    # Xcode re-signs on embed; ad hoc keeps standalone loading valid after install_name_tool.
    codesign --force --sign - --timestamp=none "$fw" 2>/dev/null

    rm -rf "${vendor:?}/$name.xcframework"
    xcodebuild -create-xcframework -framework "$fw" -output "$vendor/$name.xcframework" >/dev/null
}

for lib in "${LIBS[@]}"; do make_framework "$lib"; done

copy_licenses FFmpeg "$src/COPYING.LGPLv2.1" "$src/LICENSE.md"

# LGPL: build configuration shipped with each release alongside the source tarball.
{
    echo "FFmpeg $FFMPEG_VERSION"
    echo "Source: $FFMPEG_URL"
    echo "SHA-256: $FFMPEG_SHA256"
    echo "Script: scripts/build-ffmpeg.sh"
    echo "Patch: scripts/ffmpeg-hls.patch (libavformat/hls.c)"
    echo "Toolchain: $(xcrun clang --version | head -n 1); macOS SDK $(xcrun --sdk macosx --show-sdk-version)"
    echo
    echo "Configure:"
    for arg in "${config[@]}"; do
        [[ $arg == *' '* ]] && arg="'$arg'"
        echo "  $arg"
    done
    echo
    echo "Exported symbols: scripts/ffmpeg-symbols.txt and those the libraries import from each other."
    echo "Post-processing: install names @rpath/<lib>.framework/Versions/A/<lib>, strip -x -S, ad hoc signature."
    echo "Dropped headers: ${DROP_HEADERS[*]}"
    echo
    echo "Enabled components:"
    sed -nE 's/^#define CONFIG_([A-Z0-9_]+_(DEMUXER|MUXER|DECODER|ENCODER|PARSER|PROTOCOL|BSF|HWACCEL)) 1$/  \1/p' \
        "$build/config_components.h"
} >"$src/BUILD_CONFIG.txt"

mark_built "FFmpeg $FFMPEG_VERSION"
