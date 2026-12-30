#!/usr/bin/env bash
# Builds glslang and SPIRV-Cross as static XCFrameworks in Vendor/ (see THIRD_PARTY_NOTICES.md).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-glslang.sh [--clean]

Builds pinned glslang and SPIRV-Cross (arm64, macOS 26+), the GLSL → SPIR-V → MSL compiler of FlowGLSL:
  Vendor/glslang.xcframework            static: glslang with its C API, GLSL input only, no SPIRV-Tools
  Vendor/SPIRV-Cross.xcframework        static: SPIRV-Cross core, GLSL and MSL backends, C API
  Vendor/Licenses/<library>/            license texts
  Vendor/.work/<lib>-<ver>.tar.gz       verified source tarballs

Skips the build when outputs match this script and toolchain.

Options:
  --clean     Remove previous outputs and rebuild
  -h, --help  Show this help

Requires: Xcode, curl, shasum, cmake, ninja (brew install cmake ninja).
USAGE
}

readonly GLSLANG_VERSION=16.7.0
readonly GLSLANG_SHA256=68b6beb0d4575fdac61b0530a46a427993543124f751fd08954048b4bf6ec04e
readonly GLSLANG_URL="https://github.com/KhronosGroup/glslang/archive/refs/tags/$GLSLANG_VERSION.tar.gz"
# SPIRV-Cross tags releases by Vulkan SDK version.
readonly SPIRV_CROSS_VERSION=vulkan-sdk-1.4.370.0
readonly SPIRV_CROSS_SHA256=b18cbcbc564ba21853e2d77956de949157cf70cf50928a7f97a5287e70494093
readonly SPIRV_CROSS_URL="https://github.com/KhronosGroup/SPIRV-Cross/archive/refs/tags/$SPIRV_CROSS_VERSION.tar.gz"
readonly MACOS_MIN=26.0
readonly ARCH=arm64

# shellcheck source=scripts/lib/vendor.sh
source "$(dirname "$0")/lib/vendor.sh"
start_build "$@"
require_tools "brew install cmake ninja" cmake ninja

build="$work/glslang-$GLSLANG_VERSION-build"
licenses="$vendor/Licenses"
stamp="$work/glslang.stamp"
key="$(stamp_key cmake --version)"

outputs_exist() {
    [[ -d "$vendor/glslang.xcframework" && -d "$vendor/SPIRV-Cross.xcframework" ]] || return 1
    [[ -f "$licenses/glslang/LICENSE.txt" && -f "$licenses/SPIRV-Cross/LICENSE" ]]
}

skip_if_built "glslang $GLSLANG_VERSION and SPIRV-Cross $SPIRV_CROSS_VERSION are" "$build" \
    "$vendor/glslang.xcframework" "$vendor/SPIRV-Cross.xcframework" "$licenses/glslang" "$licenses/SPIRV-Cross"
fetch "glslang-$GLSLANG_VERSION.tar.gz" "$GLSLANG_URL" "$GLSLANG_SHA256"
fetch "SPIRV-Cross-$SPIRV_CROSS_VERSION.tar.gz" "$SPIRV_CROSS_URL" "$SPIRV_CROSS_SHA256"
rm -rf "$build"
mkdir -p "$build"

# Hidden symbols: Homebrew's VapourSynth plugins may load their own glslang into the same process (THIRD_PARTY_NOTICES.md).
# -Os: compiling runs off the data plane, once per shader and cached.
common=(
    -G Ninja -Wno-dev
    -DCMAKE_BUILD_TYPE=MinSizeRel
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" -DCMAKE_OSX_SYSROOT="$sdk"
    -DBUILD_SHARED_LIBS=OFF
    -DCMAKE_C_VISIBILITY_PRESET=hidden -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
)

# cmake_build <name> <source> <options...>: configure, build, and install into $build/<name>/stage.
cmake_build() {
    local name=$1 src=$2
    shift 2
    run_logged "$build/$name.setup.out" "cmake $name failed" \
        cmake -S "$src" -B "$build/$name" "${common[@]}" -DCMAKE_INSTALL_PREFIX="$build/$name/stage" "$@"
    run_logged "$build/$name.install.out" "build $name failed" cmake --build "$build/$name" --target install
}

# GLSL input and SPIR-V output only: no HLSL, SPIRV-Tools optimizer (ENABLE_OPT), binaries, or tests.
cmake_build glslang "$work/glslang-$GLSLANG_VERSION" \
    -DENABLE_OPT=OFF -DENABLE_HLSL=OFF -DENABLE_GLSLANG_BINARIES=OFF -DGLSLANG_TESTS=OFF -DBUILD_EXTERNAL=OFF \
    -DENABLE_PCH=OFF -DGLSLANG_ENABLE_INSTALL=ON
# MSL and the GLSL backend it derives from; no HLSL, C++, JSON reflection, util, CLI, or tests.
cmake_build spirv-cross "$work/SPIRV-Cross-$SPIRV_CROSS_VERSION" \
    -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_ENABLE_C_API=ON \
    -DSPIRV_CROSS_ENABLE_GLSL=ON -DSPIRV_CROSS_ENABLE_MSL=ON -DSPIRV_CROSS_ENABLE_HLSL=OFF \
    -DSPIRV_CROSS_ENABLE_CPP=OFF -DSPIRV_CROSS_ENABLE_REFLECT=OFF -DSPIRV_CROSS_ENABLE_UTIL=OFF \
    -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF

# Module maps sit in a directory named after the module: SwiftPM copies every static XCFramework's headers into one
# include/ (docs/architecture/packages.md#c-libraries). Both libraries are C++ behind a C API.
stage="$build/glslang/stage"
headers="$build/glslang-headers/glslang"
mkdir -p "$headers/Include" "$headers/Public"
cp "$stage/include/glslang/Include/glslang_c_interface.h" "$stage/include/glslang/Include/glslang_c_shader_types.h" \
    "$stage/include/glslang/Include/visibility.h" "$headers/Include/"
cp "$stage/include/glslang/Public/resource_limits_c.h" "$headers/Public/"
cat >"$headers/module.modulemap" <<'MAP'
module glslang [system] {
    header "Include/glslang_c_interface.h"
    header "Public/resource_limits_c.h"
    link "c++"
    export *
}
MAP
static_xcframework --hidden glslang "$build/glslang-headers" "$stage"/lib/*.a

stage="$build/spirv-cross/stage"
headers="$build/spirv-cross-headers/spirv_cross"
mkdir -p "$headers"
cp "$stage/include/spirv_cross/spirv_cross_c.h" "$stage/include/spirv_cross/spirv.h" "$headers/"
cat >"$headers/module.modulemap" <<'MAP'
module spirv_cross [system] {
    header "spirv_cross_c.h"
    link "c++"
    export *
}
MAP
static_xcframework --hidden SPIRV-Cross "$build/spirv-cross-headers" "$stage"/lib/*.a

copy_licenses glslang "$work/glslang-$GLSLANG_VERSION/LICENSE.txt" "$work/glslang-$GLSLANG_VERSION/LICENSES"
copy_licenses SPIRV-Cross "$work/SPIRV-Cross-$SPIRV_CROSS_VERSION/LICENSE" \
    "$work/SPIRV-Cross-$SPIRV_CROSS_VERSION/LICENSES"

mark_built "glslang $GLSLANG_VERSION and SPIRV-Cross $SPIRV_CROSS_VERSION"
