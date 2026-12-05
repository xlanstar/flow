#!/usr/bin/env bash
# Fails unless an app bundles exactly the license texts it must ship (LGPL compliance, THIRD_PARTY_NOTICES.md).
# Run by scripts/build.sh and `scripts/bench.sh size` on the archived app.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/check-licenses.sh <App.app>

Compares <App.app>/Contents/Resources/Licenses/ with its sources, file list and contents:
  LICENSE, NOTICE, THIRD_PARTY_NOTICES.md  from the repository root
  <library>/...                            from Vendor/Licenses/ (scripts/build-ffmpeg.sh, scripts/build-libass.sh,
                                           scripts/build-dav1d.sh, scripts/build-glslang.sh,
                                           scripts/build-libsmb2.sh)
USAGE
}

die() {
    echo "check-licenses: $*" >&2
    exit 1
}

case "${1:-}" in
    -h | --help) usage; exit 0 ;;
    "" | -*) usage >&2; exit 64 ;;
esac
[[ $# -eq 1 ]] || { usage >&2; exit 64; }

app="$(cd "$1" && pwd)"
root="$(cd "$(dirname "$0")/.." && pwd)"
bundled="$app/Contents/Resources/Licenses"
vendor="$root/Vendor/Licenses"
[[ -d $bundled ]] || die "$bundled not found"
[[ -d $vendor/FFmpeg ]] || die "$vendor/FFmpeg not found (scripts/build-ffmpeg.sh)"
[[ -d $vendor/FriBidi ]] || die "$vendor/FriBidi not found (scripts/build-libass.sh)"
[[ -d $vendor/dav1d ]] || die "$vendor/dav1d not found (scripts/build-dav1d.sh)"
[[ -d $vendor/glslang ]] || die "$vendor/glslang not found (scripts/build-glslang.sh)"
[[ -d $vendor/libsmb2 ]] || die "$vendor/libsmb2 not found (scripts/build-libsmb2.sh)"

own=(LICENSE NOTICE THIRD_PARTY_NOTICES.md)
# Xcode skips .DS_Store when copying.
expected="$({
    printf '%s\n' "${own[@]}"
    (cd "$vendor" && find . -type f ! -name .DS_Store | sed 's|^\./||')
} | sort)"
actual="$(cd "$bundled" && find . -type f | sed 's|^\./||' | sort)"
if [[ $expected != "$actual" ]]; then
    echo "check-licenses: $bundled differs from its sources (< expected, > bundled; each library in Vendor/Licenses/ needs its own entry in project.yml):" >&2
    diff <(echo "$expected") <(echo "$actual") >&2 || true
    exit 1
fi
while IFS= read -r file; do
    source="$vendor/$file"
    [[ " ${own[*]} " == *" $file "* ]] && source="$root/$file"
    cmp -s "$source" "$bundled/$file" || die "$file differs from ${source#"$root"/}"
done <<< "$expected"
