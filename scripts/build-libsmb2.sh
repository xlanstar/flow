#!/usr/bin/env bash
# Builds libsmb2 as a dynamic XCFramework in Vendor/ (LGPL; see THIRD_PARTY_NOTICES.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-libsmb2.sh [--clean]

Builds pinned libsmb2 (LGPL-2.1-or-later, arm64, macOS 26+), the SMB client of FlowNetwork, as a dynamic framework:
  Vendor/libsmb2.xcframework                    smb2.framework
  Vendor/Licenses/libsmb2/                      COPYING, LICENCE-LGPL-2.1.txt
  Vendor/.work/libsmb2-libsmb2-<ver>.tar.gz     verified source tarball
  Vendor/.work/libsmb2-libsmb2-<ver>/BUILD_CONFIG.txt   build configuration and toolchain

Skips the build when outputs match this script and toolchain.

Options:
  --clean     Remove previous outputs and rebuild
  -h, --help  Show this help

Requires: Xcode, curl, shasum, cmake, ninja (brew install cmake ninja).
USAGE
}

readonly LIBSMB2_VERSION=7.0.0
readonly LIBSMB2_SHA256=494c238c7b067781d5ceaa89bb588add88d3e6ad3733fb1f65d296ac23fc5590
readonly LIBSMB2_URL="https://github.com/sahlberg/libsmb2/archive/refs/tags/libsmb2-$LIBSMB2_VERSION.tar.gz"
readonly MACOS_MIN=26.0
readonly ARCH=arm64

# shellcheck source=scripts/lib/vendor.sh
source "$(dirname "$0")/lib/vendor.sh"
start_build "$@"
require_tools "brew install cmake ninja" cmake ninja

# GitHub's tag archive unpacks to <repository>-<tag>.
src="$work/libsmb2-libsmb2-$LIBSMB2_VERSION"
build="$work/libsmb2-$LIBSMB2_VERSION-build"
stage="$build/stage"
licenses="$vendor/Licenses/libsmb2"
stamp="$work/libsmb2.stamp"
key="$(stamp_key cmake --version)"

outputs_exist() {
    [[ -d "$vendor/libsmb2.xcframework" && -f "$licenses/COPYING" && -f "$src/BUILD_CONFIG.txt" ]]
}

skip_if_built "libsmb2 $LIBSMB2_VERSION is" "$src" "$build" "$vendor/libsmb2.xcframework" "$licenses"
# Source: kept in Vendor/.work/ for LGPL source distribution.
fetch "libsmb2-libsmb2-$LIBSMB2_VERSION.tar.gz" "$LIBSMB2_URL" "$LIBSMB2_SHA256"
rm -rf "$build"
mkdir -p "$build"

args=(
    -G Ninja -Wno-dev
    # -Os: reads wait on the network, not on libsmb2's code.
    -DCMAKE_BUILD_TYPE=MinSizeRel
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" -DCMAKE_OSX_SYSROOT="$sdk"
    # LGPL, so dynamic (ADR 7). Room for install_name_tool.
    -DBUILD_SHARED_LIBS=ON
    "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-headerpad_max_install_names -Wl,-dead_strip"
    # NTLMSSP only: Kerberos would link GSS.framework and Kerberos.framework into every launch.
    -DENABLE_LIBKRB5=OFF -DENABLE_GSSAPI=OFF
    -DENABLE_UTILS=OFF -DENABLE_EXAMPLES=OFF
)
run_logged "$build/setup.out" "cmake failed" cmake -S "$src" -B "$build/libsmb2" "${args[@]}" -DCMAKE_INSTALL_PREFIX="$stage"
run_logged "$build/install.out" "build failed" cmake --build "$build/libsmb2" --target install
grep -q "^#define HAVE_LIBKRB5" "$build/libsmb2/config.h" 2>/dev/null && die "libsmb2 built with Kerberos"

# smb2.framework: named after the headers' directory, so their <smb2/smb2-errors.h> includes resolve through -F, as
# build-ffmpeg.sh does; a versioned bundle with Xcode's Versions/A install name.
fw="$build/frameworks/smb2.framework"
mkdir -p "$fw/Versions/A/Headers" "$fw/Versions/A/Modules" "$fw/Versions/A/Resources"
cp -L "$stage/lib/libsmb2.dylib" "$fw/Versions/A/smb2"
cp "$stage/include/smb2/"*.h "$fw/Versions/A/Headers/"
install_name_tool -id "@rpath/smb2.framework/Versions/A/smb2" "$fw/Versions/A/smb2"
strip -x -S "$fw/Versions/A/smb2"
# The headers include <stdint.h> and <time.h> only under the build's HAVE_* macros, and libsmb2.h uses smb2.h's types
# without including it: an umbrella of Flow's includes them in order. libsmb2-raw.h has the server API the tests use.
cat >"$fw/Versions/A/Headers/smb2-module.h" <<'HEADER'
#include <stdint.h>
#include <sys/types.h>
#include <time.h>
#include <smb2/smb2.h>
#include <smb2/libsmb2.h>
#include <smb2/libsmb2-raw.h>
HEADER
cat >"$fw/Versions/A/Modules/module.modulemap" <<'MAP'
framework module smb2 [system] {
    umbrella header "smb2-module.h"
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
    <string>smb2</string>
    <key>CFBundleIdentifier</key>
    <string>com.github.sahlberg.libsmb2</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>smb2</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>$LIBSMB2_VERSION</string>
    <key>CFBundleVersion</key>
    <string>$LIBSMB2_VERSION</string>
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
for link in smb2 Headers Modules Resources; do
    ln -s "Versions/Current/$link" "$fw/$link"
done
# Xcode re-signs on embed; ad hoc keeps standalone loading valid after install_name_tool.
codesign --force --sign - --timestamp=none "$fw" 2>/dev/null
rm -rf "$vendor/libsmb2.xcframework"
xcodebuild -create-xcframework -framework "$fw" -output "$vendor/libsmb2.xcframework" >/dev/null

copy_licenses libsmb2 "$src/COPYING" "$src/LICENCE-LGPL-2.1.txt"

# LGPL: the build configuration ships with each release alongside the source tarball.
{
    echo "libsmb2 $LIBSMB2_VERSION"
    echo "Source: $LIBSMB2_URL"
    echo "SHA-256: $LIBSMB2_SHA256"
    echo "Script: scripts/build-libsmb2.sh"
    echo "Toolchain: $(xcrun clang --version | head -n 1); macOS SDK $(xcrun --sdk macosx --show-sdk-version); $(cmake --version | head -n 1)"
    echo
    echo "cmake:"
    for arg in "${args[@]}"; do
        [[ $arg == *' '* ]] && arg="'$arg'"
        echo "  $arg"
    done | sed "s|$sdk|<sdk>|"
    echo
    echo "Post-processing: smb2.framework, install name @rpath/smb2.framework/Versions/A/smb2, strip -x -S, ad hoc signature."
} >"$src/BUILD_CONFIG.txt"

mark_built "libsmb2 $LIBSMB2_VERSION"
