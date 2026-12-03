# shellcheck shell=bash
# Functions shared by scripts/build-<library>.sh, which source this file; they build the pinned libraries in Vendor/.
# The calling script defines usage and outputs_exist, and sets stamp, key, and build before the functions that use them.

# log <message>: prints to stderr, prefixed with the script's name.
log() {
    local name=${0##*/}
    echo "${name%.sh}: $*" >&2
}

die() {
    log "$@"
    exit 1
}

# start_build "$@": parses --clean and -h; sets clean, root, vendor, work, and sdk.
start_build() {
    clean=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --clean) clean=true ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; exit 64 ;;
        esac
        shift
    done
    root="$(cd "$(dirname "$0")/.." && pwd)"
    vendor="$root/Vendor"
    work="$vendor/.work"
    sdk="$(xcrun --sdk macosx --show-sdk-path)"
    # Compilers, including FFmpeg's configure-time host compiler, take the SDK from SDKROOT.
    export SDKROOT="$sdk"
}

# require_tools <install hint> <tool>...
require_tools() {
    local hint=$1 tool
    shift
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "$tool not found ($hint)"
    done
}

# stamp_key [<command>...]: hash of the script, this file, Xcode, the SDK, and the output of <command>.
stamp_key() {
    {
        shasum -a 256 <"$0"
        shasum -a 256 <"${BASH_SOURCE[0]}"
        xcodebuild -version
        xcrun --sdk macosx --show-sdk-version
        if [[ $# -gt 0 ]]; then "$@"; fi
    } | shasum -a 256 | cut -d' ' -f1
}

# skip_if_built <subject> <path>...: with --clean, removes the stamp and <path>s; otherwise exits when the stamp holds
# $key and outputs_exist passes. <subject> includes its verb: "dav1d 1.5.4 is".
# shellcheck disable=SC2154 # stamp and key are set by the calling script
skip_if_built() {
    local subject=$1
    shift
    if $clean; then
        rm -rf "$stamp" "$@"
    elif [[ -f $stamp && "$(<"$stamp")" == "$key" ]] && outputs_exist; then
        log "$subject up to date (use --clean to rebuild)"
        exit 0
    fi
    rm -f "$stamp"
    mkdir -p "$work"
}

# mark_built <subject>: records $key so the next run skips the build.
mark_built() {
    echo "$key" >"$stamp"
    log "built $1 into $vendor"
}

sha256_matches() { [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]]; }

# fetch <tarball> <url> <sha256>: downloads Vendor/.work/<tarball> unless it is already there with <sha256>, then
# extracts it over Vendor/.work/<tarball without .tar.*>.
fetch() {
    local tarball="$work/$1" url=$2 sha=$3
    if [[ -f $tarball ]] && ! sha256_matches "$tarball" "$sha"; then
        log "checksum mismatch for $1, downloading again"
        rm -f "$tarball"
    fi
    if [[ ! -f $tarball ]]; then
        curl -fL --retry 3 -o "$tarball.part" "$url"
        sha256_matches "$tarball.part" "$sha" || die "SHA-256 mismatch for $url"
        mv "$tarball.part" "$tarball"
    fi
    rm -rf "${tarball%.tar.*}"
    tar -xf "$tarball" -C "$work"
}

# run_logged <log> <failure> <command>...: appends the output to <log>; on failure prints its end and dies.
run_logged() {
    local output=$1 failure=$2
    shift 2
    "$@" >>"$output" 2>&1 || { tail -n 30 "$output" >&2; die "$failure"; }
}

# static_xcframework [--hidden] <name> <headers> <archive>...: Vendor/<name>.xcframework holding the archives as one
# stripped lib<name>.a (libass keeps its name). --hidden fails if the library exports a symbol.
# shellcheck disable=SC2154 # build is set by the calling script
static_xcframework() {
    local hidden=false
    if [[ $1 == --hidden ]]; then
        hidden=true
        shift
    fi
    local name=$1 headers=$2 lib="$build/lib${1#lib}.a"
    shift 2
    # A single archive stays as built; libtool would only rewrite it.
    if [[ $# -eq 1 ]]; then
        cp "$1" "$lib"
    else
        libtool -static -o "$lib" "$@" 2>/dev/null
    fi
    strip -S "$lib"
    if $hidden; then
        # Every defined symbol is hidden (private external): nothing leaves the image that links it.
        local exported
        exported="$(nm -m "$lib" 2>/dev/null | grep -E '^[0-9a-f]+ \([^)]*\) (weak )?external ' || true)"
        [[ -z $exported ]] || die "$name exports symbols, e.g. ${exported%%$'\n'*}"
    fi
    rm -rf "$vendor/$name.xcframework"
    xcodebuild -create-xcframework -library "$lib" -headers "$headers" -output "$vendor/$name.xcframework" >/dev/null
}

# copy_licenses <library> <path>...: Vendor/Licenses/<library>/ holds exactly <path>s.
copy_licenses() {
    local dir="$vendor/Licenses/$1"
    shift
    rm -rf "$dir"
    mkdir -p "$dir"
    cp -R "$@" "$dir/"
}
