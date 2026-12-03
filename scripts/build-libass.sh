#!/usr/bin/env bash
# Builds libass with FreeType and HarfBuzz as a static XCFramework, and FriBidi (LGPL) as a dynamic one, in Vendor/
# (see THIRD_PARTY_NOTICES.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-libass.sh [--clean]

Builds pinned libass and its dependencies (arm64, macOS 26+):
  Vendor/libass.xcframework       static: libass (ISC), FreeType (FTL), HarfBuzz (MIT)
  Vendor/fribidi.xcframework      dynamic: FriBidi (LGPL-2.1-or-later)
  Vendor/Licenses/<library>/      license texts
  Vendor/.work/<lib>-<ver>.tar.xz               verified source tarballs
  Vendor/.work/fribidi-<ver>/BUILD_CONFIG.txt   FriBidi's build configuration and toolchain

Skips the build when outputs match this script and toolchain.

Options:
  --clean     Remove previous outputs and rebuild
  -h, --help  Show this help

Requires: Xcode, curl, shasum, meson, ninja (brew install meson ninja).
USAGE
}

readonly LIBASS_VERSION=0.17.5
readonly LIBASS_SHA256=2dca25c0e0c837ddf00b52011b3f82cac1e4ddd3ad018227806b0c2288864acc
readonly LIBASS_URL="https://github.com/libass/libass/releases/download/$LIBASS_VERSION/libass-$LIBASS_VERSION.tar.xz"
readonly FREETYPE_VERSION=2.15.0
readonly FREETYPE_SHA256=93cd47eb719c325107f2d3cf087d06299e944c3b48a40b55537302304dea1dd5
readonly FREETYPE_URL="https://download.savannah.gnu.org/releases/freetype/freetype-$FREETYPE_VERSION.tar.xz"
readonly HARFBUZZ_VERSION=15.1.0
readonly HARFBUZZ_SHA256=0fc7c565443a5f4be7da65ac5ee5bd737d9b158dc908708b7689a0a5796b0c8d
readonly HARFBUZZ_URL="https://github.com/harfbuzz/harfbuzz/releases/download/$HARFBUZZ_VERSION/harfbuzz-$HARFBUZZ_VERSION.tar.xz"
readonly FRIBIDI_VERSION=1.0.18
readonly FRIBIDI_SHA256=1de5e8073d035388b71d0b2d452b1da1f8caeea8a7702997b401fe1b6250727f
readonly FRIBIDI_URL="https://github.com/fribidi/fribidi/releases/download/v$FRIBIDI_VERSION/fribidi-$FRIBIDI_VERSION.tar.xz"
readonly MACOS_MIN=26.0
readonly ARCH=arm64

# shellcheck source=scripts/lib/vendor.sh
source "$(dirname "$0")/lib/vendor.sh"
start_build "$@"
require_tools "brew install meson ninja" meson ninja

build="$work/libass-$LIBASS_VERSION-build"
# Installed headers, static libraries, and pkg-config files that later builds find.
stage="$build/stage"
licenses="$vendor/Licenses"
stamp="$work/libass.stamp"
fribidi_src="$work/fribidi-$FRIBIDI_VERSION"
key="$(stamp_key meson --version)"

outputs_exist() {
    [[ -d "$vendor/libass.xcframework" && -d "$vendor/fribidi.xcframework" ]] || return 1
    [[ -f "$licenses/FriBidi/COPYING" && -f "$fribidi_src/BUILD_CONFIG.txt" ]]
}

skip_if_built "libass $LIBASS_VERSION is" "$build" "$fribidi_src" "$vendor/libass.xcframework" \
    "$vendor/fribidi.xcframework" "$licenses/libass" "$licenses/FreeType" "$licenses/HarfBuzz" "$licenses/FriBidi"

# Sources: verified tarballs stay in Vendor/.work/ (FriBidi's for LGPL source distribution).
fetch "libass-$LIBASS_VERSION.tar.xz" "$LIBASS_URL" "$LIBASS_SHA256"
fetch "freetype-$FREETYPE_VERSION.tar.xz" "$FREETYPE_URL" "$FREETYPE_SHA256"
fetch "harfbuzz-$HARFBUZZ_VERSION.tar.xz" "$HARFBUZZ_URL" "$HARFBUZZ_SHA256"
fetch "fribidi-$FRIBIDI_VERSION.tar.xz" "$FRIBIDI_URL" "$FRIBIDI_SHA256"
rm -rf "$build"
mkdir -p "$build" "$stage"

flags="-arch $ARCH -mmacosx-version-min=$MACOS_MIN"
export CFLAGS="$flags" CXXFLAGS="$flags" OBJCFLAGS="$flags"
export LDFLAGS="$flags -Wl,-headerpad_max_install_names"
# Only what this script built: never Homebrew's FreeType, HarfBuzz, or FriBidi.
export PKG_CONFIG_LIBDIR="$stage/lib/pkgconfig"
unset PKG_CONFIG_PATH
# libass tags its version with `git describe`; stop git from finding Flow's repository around Vendor/.work/.
export GIT_CEILING_DIRECTORIES="$work"

common=(
    --prefix="$stage" --libdir=lib
    --buildtype=release -Db_ndebug=true
    --default-library=static
    # Never fetch subprojects; a missing dependency is an error.
    --wrap-mode=nodownload
)
# Per-library meson options.
options() {
    case "$1" in
        # LGPL, so dynamic (ADR 7); deprecated API kept so a user-built replacement stays compatible.
        fribidi) echo "--default-library=shared -Ddocs=false -Dbin=false -Dtests=false" ;;
        # Outline fonts only (TrueType, CFF, OpenType, and Apple's HVF, which system CJK fonts such as PingFang UI
        # use through the system libhvf); no compressed, bitmap, or color glyph formats. FreeType and HarfBuzz use
        # -Os: 0.41 MB smaller; each frame showing a subtitle takes 1-6 µs more (Latin and CJK to Arabic, M4 Max).
        freetype) echo "--buildtype=minsize -Dbrotli=disabled -Dbzip2=disabled -Dharfbuzz=disabled -Dpng=disabled
            -Dzlib=disabled -Dhvf=enabled -Dmmap=enabled" ;;
        # Shaping only: no ICU, GLib, Cairo, subsetter, raster, vector, or GPU libraries. libass brings its own
        # FreeType font funcs, so no hb-ft either.
        harfbuzz) echo "--buildtype=minsize -Dfreetype=disabled -Dglib=disabled -Dgobject=disabled -Dcairo=disabled
            -Dchafa=disabled -Dicu=disabled -Dpng=disabled -Dzlib=disabled -Dgraphite2=disabled -Dcoretext=disabled
            -Dsubset=disabled -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dgpu_demo=disabled -Dtests=disabled
            -Dintrospection=disabled -Ddocs=disabled -Dutilities=disabled -Dbenchmark=disabled" ;;
        # Core Text finds system fonts; ASM is the aarch64 rasterizer and blur.
        libass) echo "-Dcoretext=enabled -Dfontconfig=disabled -Ddirectwrite=disabled -Dlibunibreak=disabled
            -Dasm=enabled -Drequire-system-font-provider=true -Dtest=disabled -Dcompare=disabled -Dprofile=disabled
            -Dfuzz=disabled -Dcheckasm=disabled" ;;
    esac
}

# FreeType modules libass and HarfBuzz use: TrueType, CFF, HVF, SFNT, PostScript hinting, the autofitter, and the
# smooth rasterizer; the rest is dropped from modules.cfg.
cat >"$work/freetype-$FREETYPE_VERSION/modules.cfg" <<'CFG'
FONT_MODULES += truetype
FONT_MODULES += cff
FONT_MODULES += hvf
FONT_MODULES += sfnt
HINTING_MODULES += autofit
HINTING_MODULES += pshinter
RASTER_MODULES += smooth
AUX_MODULES += psaux
AUX_MODULES += psnames
BASE_EXTENSIONS += ftbbox.c
BASE_EXTENSIONS += ftbitmap.c
BASE_EXTENSIONS += ftglyph.c
BASE_EXTENSIONS += ftmm.c
BASE_EXTENSIONS += ftsynth.c
BASE_EXTENSIONS += fttype1.c
CFG

# FreeType and HarfBuzz features libass does not use, 0.25 MB: subtitles render bit-identical across every system font
# family (Latin, CJK, Arabic, Indic, Southeast Asian, vertical, synthetic bold and italic) in the same time.
# FreeType: libass loads outlines without FT_LOAD_COLOR, so no color layers or OT-SVG; no BDF properties; no Adobe
# Glyph List, which only names glyphs into a Unicode charmap for a font without one (libass then takes the first
# charmap). TrueType `post` glyph names stay: ttcmap.c needs them to link.
ftoption="$work/freetype-$FREETYPE_VERSION/include/freetype/config/ftoption.h"
for option in FT_CONFIG_OPTION_ADOBE_GLYPH_LIST FT_CONFIG_OPTION_SVG TT_CONFIG_OPTION_COLOR_LAYERS \
    TT_CONFIG_OPTION_BDF; do
    grep -q "^#define $option\$" "$ftoption" || die "$option not found in ftoption.h"
    sed -i '' "s|^#define $option\$|/* #undef $option */|" "$ftoption"
done

# HarfBuzz (hb-config.hh): libass sets every per-glyph font func on a sub font, so the parent's `ot` funcs only answer
# font-wide extents: their draw, paint, color, bitmap, CFF, and glyph-name paths are unused, as are the APIs for
# debugging, files, and tables libass does not read. Deprecated API stays: libass sets the vertical kerning func.
cat >"$work/harfbuzz-$HARFBUZZ_VERSION/src/config-override.h" <<'H'
#define HB_NO_ATEXIT
#define HB_NO_BITMAP
#define HB_NO_BUFFER_MESSAGE
#define HB_NO_BUFFER_SERIALIZE
#define HB_NO_BUFFER_VERIFY
#define HB_NO_COLOR
#define HB_NO_DRAW
#define HB_NO_ERRNO
#define HB_NO_FACE_COLLECT_UNICODES
#define HB_NO_GETENV
#define HB_NO_LAYOUT_COLLECT_GLYPHS
#define HB_NO_LAYOUT_FEATURE_PARAMS
#define HB_NO_LAYOUT_RARELY_USED
#define HB_NO_LAYOUT_UNUSED
#define HB_NO_MATH
#define HB_NO_META
#define HB_NO_MMAP
#define HB_NO_NAME
#define HB_NO_OPEN
#define HB_NO_OT_FONT_GLYPH_NAMES
#define HB_NO_VAR_COMPOSITES
H

# Dependency order: FriBidi, FreeType, and HarfBuzz before libass.
for lib in fribidi freetype harfbuzz libass; do
    version_var="$(tr '[:lower:]' '[:upper:]' <<<"$lib")_VERSION"
    src="$work/$lib-${!version_var}"
    # shellcheck disable=SC2207 # word splitting of option lists is intended
    args=("${common[@]}" $(options "$lib"))
    echo "${args[@]}" >"$build/$lib.args"
    cxxflags="$flags"
    [[ $lib != harfbuzz ]] || cxxflags+=" -DHAVE_CONFIG_OVERRIDE_H"
    run_logged "$build/$lib.setup.out" "meson setup $lib failed" \
        env CXXFLAGS="$cxxflags" meson setup "$build/$lib" "$src" "${args[@]}"
    run_logged "$build/$lib.install.out" "build $lib failed" meson install -C "$build/$lib"
done
grep -q "^#define CONFIG_CORETEXT 1" "$build/libass/config.h" || die "libass has no Core Text font provider"

# libass.a: libass with FreeType and HarfBuzz merged, so the module links one static library.
headers="$build/libass-headers"
mkdir -p "$headers/ass"
cp "$stage/include/ass/ass.h" "$stage/include/ass/ass_types.h" "$headers/ass/"
# Autolinks what the static archive needs: HarfBuzz is C++, FreeType's HVF driver uses libhvf, the font provider
# uses Core Text.
cat >"$headers/module.modulemap" <<'MAP'
module libass [system] {
    header "ass/ass.h"
    link "c++"
    link "hvf"
    link "iconv"
    link framework "CoreText"
    link framework "CoreFoundation"
    link framework "CoreGraphics"
    export *
}
MAP
static_xcframework libass "$headers" "$stage/lib/libass.a" "$stage/lib/libfreetype.a" "$stage/lib/libharfbuzz.a"

# fribidi.framework: a versioned bundle with Xcode's Versions/A install name, as build-ffmpeg.sh does.
fw="$build/frameworks/fribidi.framework"
mkdir -p "$fw/Versions/A/Headers" "$fw/Versions/A/Modules" "$fw/Versions/A/Resources"
cp -L "$stage/lib/libfribidi.dylib" "$fw/Versions/A/fribidi"
cp "$stage/include/fribidi/"*.h "$fw/Versions/A/Headers/"
install_name_tool -id "@rpath/fribidi.framework/Versions/A/fribidi" "$fw/Versions/A/fribidi"
strip -x -S "$fw/Versions/A/fribidi"
cat >"$fw/Versions/A/Modules/module.modulemap" <<'MAP'
framework module fribidi [system] {
    umbrella header "fribidi.h"
    export *
}
MAP
cat >"$fw/Versions/A/Resources/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>fribidi</string>
    <key>CFBundleIdentifier</key>
    <string>org.freedesktop.fribidi</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>fribidi</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>$FRIBIDI_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$FRIBIDI_VERSION</string>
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
for link in fribidi Headers Modules Resources; do
    ln -s "Versions/Current/$link" "$fw/$link"
done
codesign --force --sign - --timestamp=none "$fw" 2>/dev/null
rm -rf "$vendor/fribidi.xcframework"
xcodebuild -create-xcframework -framework "$fw" -output "$vendor/fribidi.xcframework" >/dev/null

copy_licenses libass "$work/libass-$LIBASS_VERSION/COPYING"
copy_licenses FreeType "$work/freetype-$FREETYPE_VERSION/LICENSE.TXT" "$work/freetype-$FREETYPE_VERSION/docs/FTL.TXT"
copy_licenses HarfBuzz "$work/harfbuzz-$HARFBUZZ_VERSION/COPYING"
# The Universal Shaping Engine data compiled into HarfBuzz carries its own MIT notice.
cp "$work/harfbuzz-$HARFBUZZ_VERSION/src/ms-use/COPYING" "$licenses/HarfBuzz/COPYING.ms-use"
copy_licenses FriBidi "$fribidi_src/COPYING"

# LGPL: FriBidi's build configuration ships with each release alongside its source tarball.
{
    echo "FriBidi $FRIBIDI_VERSION"
    echo "Source: $FRIBIDI_URL"
    echo "SHA-256: $FRIBIDI_SHA256"
    echo "Script: scripts/build-libass.sh"
    echo "Toolchain: $(xcrun clang --version | head -n 1); macOS SDK $(xcrun --sdk macosx --show-sdk-version); meson $(meson --version)"
    echo "Flags: $flags"
    echo
    echo "meson setup:"
    tr ' ' '\n' <"$build/fribidi.args" | sed -e '/^$/d' -e "s|$stage|<prefix>|" -e 's/^/  /'
    echo
    echo "Post-processing: install name @rpath/fribidi.framework/Versions/A/fribidi, strip -x -S, ad hoc signature."
} >"$fribidi_src/BUILD_CONFIG.txt"

mark_built "libass $LIBASS_VERSION"
