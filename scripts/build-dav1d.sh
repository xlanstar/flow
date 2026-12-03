#!/usr/bin/env bash
# Builds dav1d as a static XCFramework in Vendor/ (see THIRD_PARTY_NOTICES.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-dav1d.sh [--clean]

Builds pinned dav1d (BSD-2-Clause, arm64, macOS 26+), the AV1 decoder of FlowDav1d:
  Vendor/dav1d.xcframework              static library with its headers
  Vendor/Licenses/dav1d/                license text
  Vendor/.work/dav1d-<ver>.tar.xz       verified source tarball

Skips the build when outputs match this script and toolchain.

Options:
  --clean     Remove previous outputs and rebuild
  -h, --help  Show this help

Requires: Xcode, curl, shasum, meson, ninja (brew install meson ninja).
USAGE
}

readonly DAV1D_VERSION=1.5.4
readonly DAV1D_SHA256=686616b7c69eb88d44459391ab25cac13b6647a3b288835c5784e71c1514a5c5
readonly DAV1D_URL="https://downloads.videolan.org/pub/videolan/dav1d/$DAV1D_VERSION/dav1d-$DAV1D_VERSION.tar.xz"
readonly MACOS_MIN=26.0
readonly ARCH=arm64

# shellcheck source=scripts/lib/vendor.sh
source "$(dirname "$0")/lib/vendor.sh"
start_build "$@"
require_tools "brew install meson ninja" meson ninja

src="$work/dav1d-$DAV1D_VERSION"
build="$work/dav1d-$DAV1D_VERSION-build"
stage="$build/stage"
licenses="$vendor/Licenses/dav1d"
stamp="$work/dav1d.stamp"
key="$(stamp_key meson --version)"

outputs_exist() {
    [[ -d "$vendor/dav1d.xcframework" && -f "$licenses/COPYING" ]]
}

skip_if_built "dav1d $DAV1D_VERSION is" "$src" "$build" "$vendor/dav1d.xcframework" "$licenses"
fetch "dav1d-$DAV1D_VERSION.tar.xz" "$DAV1D_URL" "$DAV1D_SHA256"
rm -rf "$build"
mkdir -p "$build"

flags="-arch $ARCH -mmacosx-version-min=$MACOS_MIN"
export CFLAGS="$flags" LDFLAGS="$flags"
# dav1d tags its version with `git describe`; stop git from finding Flow's repository around Vendor/.work/.
export GIT_CEILING_DIRECTORIES="$work"
args=(
    --prefix="$stage" --libdir=lib
    --default-library=static -Db_ndebug=true
    # -Os with redundant DSP functions trimmed: 82 KB smaller than -O2, same decode time (the NEON assembly does the
    # work; 1080p 10-bit on one thread of an M4 Max).
    --buildtype=minsize -Dtrim_dsp=true
    # 8-bit and 10-bit (the 16 bpc code); FlowDav1d has no 12-bit layout yet, but the same code decodes it.
    -Dbitdepths=8,16 -Denable_asm=true
    -Dlogging=false -Denable_tools=false -Denable_tests=false -Denable_examples=false -Denable_docs=false
    -Dxxhash_muxer=disabled
    # Never fetch subprojects; a missing dependency is an error.
    --wrap-mode=nodownload
)
run_logged "$build/setup.out" "meson setup failed" meson setup "$build/dav1d" "$src" "${args[@]}"
run_logged "$build/install.out" "build failed" meson install -C "$build/dav1d"
grep -q "^#define HAVE_ASM 1" "$build/dav1d/config.h" || die "dav1d built without its assembly"

headers="$build/headers"
mkdir -p "$headers/dav1d"
cp "$stage/include/dav1d/"*.h "$headers/dav1d/"
# In dav1d/, where clang looks for module dav1d: SwiftPM copies every static XCFramework's headers into one include/,
# so a module.modulemap at the top would collide with libass's.
cat >"$headers/dav1d/module.modulemap" <<'MAP'
module dav1d [system] {
    header "dav1d.h"
    export *
}
MAP
static_xcframework dav1d "$headers" "$stage/lib/libdav1d.a"

copy_licenses dav1d "$src/COPYING"

mark_built "dav1d $DAV1D_VERSION"
