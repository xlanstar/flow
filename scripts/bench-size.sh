#!/usr/bin/env bash
# Binary size report (docs/benchmark.md#binary-size) as JSON on stdout.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/bench-size.sh <App.app | executable> [--link-map <path>] [--arch <arch>]

Prints a JSON size report to stdout:
  totalBytes         sum of regular file sizes
  executable         main executable: bytes, segments (vmsize/filesize), linked dylibs, and those
                     (extraDylibs) outside the dylibs AppKit links, directly or through others
  frameworks         Contents/Frameworks/* sizes
  metallibs          *.metallib sizes
  resources          Contents/Resources/* sizes without metallibs, which metallibs counts
  linkMap            symbol bytes per module, when --link-map is given

Measure the stripped Release arm64 product. Produce a link map with
`-Xlinker -map -Xlinker <path>` (SwiftPM) or LD_GENERATE_MAP_FILE=YES (Xcode).
Modules are keyed by archive name, the last `<Target>.build/` path component,
`Packages/<X>/` or `Modules/<X>/`, else the object file name.

Options:
  --link-map <path>  ld64 link map of the same executable
  --arch <arch>      Slice to inspect (default: arm64e if present, else arm64)
  -h, --help         Show this help

Requires: otool, lipo, plutil, dyld_info, jq (all ship with macOS and Xcode).
USAGE
}

die() {
    echo "bench-size: $*" >&2
    exit 1
}

target=""
link_map=""
arch=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h | --help) usage; exit 0 ;;
        --link-map) [[ $# -ge 2 ]] || die "--link-map needs a path"; link_map="$2"; shift 2 ;;
        --arch) [[ $# -ge 2 ]] || die "--arch needs a value"; arch="$2"; shift 2 ;;
        -*) usage >&2; exit 64 ;;
        *) [[ -z "$target" ]] || die "unexpected argument: $1"; target="$1"; shift ;;
    esac
done
[[ -n "$target" ]] || { usage >&2; exit 64; }
[[ -e "$target" ]] || die "not found: $target"
[[ -z "$link_map" || -f "$link_map" ]] || die "link map not found: $link_map"
command -v jq > /dev/null || die "jq not found"
command -v dyld_info > /dev/null || die "dyld_info not found"

# Sum of regular file sizes; symlinks (framework Versions/Current) are not double counted.
bytes_of() {
    find "$1" -type f -print0 | xargs -0 stat -f %z | awk '{ sum += $1 } END { print sum + 0 }'
}

# Regular file sizes under $1 without *.metallib.
bytes_without_metallibs() {
    find "$1" -type f -not -name '*.metallib' -print0 | xargs -0 -r stat -f %z | awk '{ sum += $1 } END { print sum + 0 }'
}

# "<name>\t<bytes>" lines -> [{name, bytes}]
pairs_to_json() {
    jq -Rn '[inputs | select(length > 0) | split("\t") | {name: .[0], bytes: (.[1] | tonumber)}]'
}

if [[ -d "$target" ]]; then
    kind="app"
    plist="$target/Contents/Info.plist"
    [[ -f "$plist" ]] || die "not an app bundle: $target"
    name="$(plutil -extract CFBundleExecutable raw -o - "$plist")"
    executable="$target/Contents/MacOS/$name"
else
    kind="executable"
    executable="$target"
fi
[[ -f "$executable" ]] || die "executable not found: $executable"

archs="$(lipo -archs "$executable")"
if [[ -z "$arch" ]]; then
    case " $archs " in
        *" arm64e "*) arch="arm64e" ;;
        *" arm64 "*) arch="arm64" ;;
        *) die "no arm64 slice in $executable ($archs)" ;;
    esac
fi

# LC_SEGMENT_64 -> "<segname>\t<vmsize>\t<filesize>"; section headers also carry segname, so take the first.
segments="$(otool -arch "$arch" -l "$executable" | awk '
    function num(s,   i, c, n) {
        if (s !~ /^0x/) return s + 0
        n = 0
        for (i = 3; i <= length(s); i++) {
            c = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
            n = n * 16 + c
        }
        return n
    }
    $1 == "Load" { inseg = 0 }
    $1 == "cmd" { inseg = ($2 == "LC_SEGMENT_64"); seg = ""; vm = "" }
    inseg && $1 == "segname" && seg == "" { seg = $2 }
    inseg && $1 == "vmsize" { vm = num($2) }
    inseg && $1 == "filesize" { printf "%s\t%.0f\t%.0f\n", seg, vm, num($2); inseg = 0 }
' | jq -Rn '[inputs | select(length > 0) | split("\t") | {(.[0]): {vmsize: (.[1] | tonumber), filesize: (.[2] | tonumber)}}] | add // {}')"

# Fat files: size of the first slice for $arch; thin files have no "architecture" lines.
slice_bytes="$(lipo -detailed_info "$executable" | awk -v arch="$arch" '
    $1 == "architecture" { match_arch = ($2 == arch) }
    match_arch && $1 == "size" { print $2; exit }
')"
[[ -n "$slice_bytes" ]] || slice_bytes="$(stat -f %z "$executable")"

dylib_paths="$(otool -arch "$arch" -L "$executable" | tail -n +2 | awk '{ print $1 }')"
dylibs="$(printf '%s\n' "$dylib_paths" | jq -Rn '[inputs | select(length > 0)]')"

# Dylibs a minimal AppKit app loads add no launch work (docs/benchmark.md#binary-size). The static closure over the
# shared cache is deterministic and takes a fraction of a second. Lazy edges count too: a minimal AppKit app loads
# most of them at launch (DYLD_PRINT_LIBRARIES), and the closure without them misses hundreds.
appkit_closure() {
    local closure frontier deps
    closure="/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"
    frontier="$closure"
    while [[ -n "$frontier" ]]; do
        # "<path> [<arch>]:" heads each image; dependency lines end in the path after optional attributes.
        deps="$(printf '%s\n' "$frontier" | xargs dyld_info -dependents 2> /dev/null |
            awk '$NF ~ /^\// { print $NF }' | sort -u)"
        frontier="$(comm -13 <(printf '%s\n' "$closure") <(printf '%s\n' "$deps"))"
        [[ -z "$frontier" ]] || closure="$(printf '%s\n%s\n' "$closure" "$frontier" | sort -u)"
    done
    printf '%s\n' "$closure"
}
appkit_dylibs="$(appkit_closure)"
grep -qx /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation <<< "$appkit_dylibs" ||
    die "dyld_info found no AppKit dependents"
extra_dylibs="$(comm -23 <(printf '%s\n' "$dylib_paths" | sort -u) <(printf '%s\n' "$appkit_dylibs") |
    jq -Rn '[inputs | select(length > 0)]')"

frameworks="[]"
metallibs="[]"
resources="[]"
if [[ "$kind" == "app" ]]; then
    if [[ -d "$target/Contents/Frameworks" ]]; then
        frameworks="$(
            find "$target/Contents/Frameworks" -mindepth 1 -maxdepth 1 -print0 | sort -z |
                while IFS= read -r -d '' item; do
                    printf '%s\t%s\n' "$(basename "$item")" "$(bytes_of "$item")"
                done | pairs_to_json
        )"
    fi
    metallibs="$(
        find "$target" -type f -name '*.metallib' -print0 | sort -z |
            while IFS= read -r -d '' item; do
                printf '%s\t%s\n' "${item#"$target"/}" "$(stat -f %z "$item")"
            done | pairs_to_json
    )"
    # Bundles holding only a metallib come to 0 bytes and are left out.
    if [[ -d "$target/Contents/Resources" ]]; then
        resources="$(
            find "$target/Contents/Resources" -mindepth 1 -maxdepth 1 -print0 | sort -z |
                while IFS= read -r -d '' item; do
                    printf '%s\t%s\n' "$(basename "$item")" "$(bytes_without_metallibs "$item")"
                done | awk -F '\t' '$2 > 0' | pairs_to_json
        )"
    fi
fi

link_map_json="null"
if [[ -n "$link_map" ]]; then
    # ld64 map: "# Object files:" maps [index] -> path; "# Symbols:" lists address, size, [index], name.
    link_map_json="$(awk '
        function num(s,   i, c, n) {
            n = 0
            for (i = 3; i <= length(s); i++) {
                c = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
                n = n * 16 + c
            }
            return n
        }
        function module_of(path,   m, parts, count, i, base) {
            if (path == "linker synthesized") return "<linker>"
            if (match(path, /[^\/]+\.a\(/)) {
                m = substr(path, RSTART, RLENGTH - 3)
                sub(/^lib/, "", m)
                return m
            }
            count = split(path, parts, "/")
            for (i = count - 1; i >= 1; i--) {
                if (parts[i] ~ /.\.build$/) {
                    m = parts[i]
                    sub(/\.build$/, "", m)
                    sub(/-[a-z]$/, "", m)  # Swift Build suffixes (FlowMedia-t.build)
                    return m
                }
            }
            for (i = 1; i < count - 1; i++) {
                if (parts[i] == "Packages" || parts[i] == "Modules") return parts[i + 1]
            }
            base = parts[count]
            sub(/\.[^.]*$/, "", base)
            return base
        }
        /^# Object files:/ { section = "objects"; next }
        /^# Sections:/ { section = "sections"; next }
        /^# Symbols:/ { section = "symbols"; next }
        /^# Dead Stripped Symbols:/ { section = "dead"; next }
        /^#/ { next }
        section == "objects" && match($0, /^\[ *[0-9]+\] /) {
            idx = substr($0, 2, RLENGTH - 3) + 0
            owner[idx] = module_of(substr($0, RLENGTH + 1))
        }
        section == "symbols" && $1 ~ /^0x/ && match($0, /\[ *[0-9]+\]/) {
            idx = substr($0, RSTART + 1, RLENGTH - 2) + 0
            size = num($2)
            bytes[owner[idx]] += size
            total += size
        }
        END {
            printf "total\t%.0f\n", total
            for (m in bytes) if (bytes[m] > 0) printf "module\t%s\t%.0f\n", m, bytes[m]
        }
    ' "$link_map" | jq -Rn --arg path "$link_map" '
        [inputs | select(length > 0) | split("\t")] as $rows
        | {
            path: $path,
            symbolBytes: ($rows | map(select(.[0] == "total"))[0][1] | tonumber),
            byModule: ($rows | map(select(.[0] == "module") | {(.[1]): (.[2] | tonumber)}) | add // {})
          }
    ')"
fi

jq -n \
    --arg path "$target" \
    --arg kind "$kind" \
    --arg arch "$arch" \
    --arg archs "$archs" \
    --arg executable "$executable" \
    --argjson totalBytes "$(bytes_of "$target")" \
    --argjson executableBytes "$(stat -f %z "$executable")" \
    --argjson sliceBytes "$slice_bytes" \
    --argjson segments "$segments" \
    --argjson dylibs "$dylibs" \
    --argjson extraDylibs "$extra_dylibs" \
    --argjson frameworks "$frameworks" \
    --argjson metallibs "$metallibs" \
    --argjson resources "$resources" \
    --argjson linkMap "$link_map_json" \
    '{
        path: $path,
        kind: $kind,
        totalBytes: $totalBytes,
        executable: {
            path: $executable,
            bytes: $executableBytes,
            archs: ($archs | split(" ")),
            arch: $arch,
            sliceBytes: $sliceBytes,
            segments: $segments,
            dylibCount: ($dylibs | length),
            dylibs: $dylibs,
            extraDylibCount: ($extraDylibs | length),
            extraDylibs: $extraDylibs
        },
        frameworks: $frameworks,
        metallibs: $metallibs,
        resources: $resources,
        linkMap: $linkMap
    }'
