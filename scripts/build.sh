#!/usr/bin/env bash
# Builds the Release Flow.app, flow-module, and flow-module-conformance, ad hoc signed; scripts/sign.sh signs them for distribution
# (.agents/skills/release/).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build.sh

Regenerates Flow.xcodeproj and archives FlowMac (Release, ad hoc signed, no Hardened Runtime), then builds the module
authors' tool flow-module and its conformance runner (Release, arm64) into build/release/:
  Flow.xcarchive           archive with dSYMs
  Flow.app                 the archived app; Instruments can attach to it, scripts/sign.sh signs it for distribution
  flow-module              the tool, released with the same version as Flow.app; scripts/sign.sh signs it
  flow-module-conformance  what flow-module test runs, released with it; scripts/sign.sh signs it
Fails when the app's license texts differ from their sources (scripts/check-licenses.sh).
Requires the XCFrameworks and license texts from scripts/build-ffmpeg.sh, scripts/build-libass.sh,
scripts/build-dav1d.sh, scripts/build-glslang.sh, and scripts/build-libsmb2.sh.
USAGE
}

die() {
    echo "build: $*" >&2
    exit 1
}

case "${1:-}" in
    "") ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
esac

cd "$(dirname "$0")/.."
for lib in libavutil libswresample libavcodec libavformat; do
    [[ -d Vendor/$lib.xcframework ]] || die "Vendor/$lib.xcframework not found (scripts/build-ffmpeg.sh)"
done
for lib in libass fribidi; do
    [[ -d Vendor/$lib.xcframework ]] || die "Vendor/$lib.xcframework not found (scripts/build-libass.sh)"
done
[[ -d Vendor/dav1d.xcframework ]] || die "Vendor/dav1d.xcframework not found (scripts/build-dav1d.sh)"
[[ -d Vendor/libsmb2.xcframework ]] || die "Vendor/libsmb2.xcframework not found (scripts/build-libsmb2.sh)"
# project.yml lists every package, so the project resolves FlowGLSL's binary targets too.
for lib in glslang SPIRV-Cross; do
    [[ -d Vendor/$lib.xcframework ]] || die "Vendor/$lib.xcframework not found (scripts/build-glslang.sh)"
done
# Always regenerate: a stale project would archive an outdated version or file list.
scripts/generate-project.sh

out="build/release"
rm -rf "$out"
mkdir -p "$out"

# ARCHS=arm64 keeps package targets from also building x86_64; the app is arm64 only. KEEP_PRIVATE_EXTERNS: see
# docs/architecture/packages.md#optimization-levels.
xcodebuild archive -quiet -project Flow.xcodeproj -scheme FlowMac -configuration Release \
    -destination 'generic/platform=macOS' -skipPackagePluginValidation -archivePath "$out/Flow.xcarchive" \
    ARCHS=arm64 KEEP_PRIVATE_EXTERNS=YES
ditto "$out/Flow.xcarchive/Products/Applications/Flow.app" "$out/Flow.app"
scripts/check-licenses.sh "$out/Flow.app"
codesign --verify --deep --strict "$out/Flow.app"

# arm64 like the app and the modules flow-module builds (docs/architecture/modules.md#sdk); flow-module test runs the
# runner next to flow-module.
for tool in Packages/ModuleTools:flow-module Modules/External:flow-module-conformance; do
    package="${tool%%:*}" product="${tool#*:}"
    swift build -c release --arch arm64 --package-path "$package" --product "$product"
    ditto "$(swift build -c release --arch arm64 --package-path "$package" --show-bin-path)/$product" "$out/$product"
    codesign --verify --strict "$out/$product"
done

echo "build: $out/Flow.app, $out/Flow.xcarchive, $out/flow-module, $out/flow-module-conformance" >&2
