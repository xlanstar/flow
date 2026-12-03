#!/usr/bin/env bash
# Forbids CPU pixel access and GPU readback/upload in module sources (docs/benchmark.md#zero-copy). Exceptions go in
# scripts/zero-copy-allowlist, one path per line with the reason. Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly PATTERN='\b(CVPixelBufferLockBaseAddress|IOSurfaceLock|getBytes)\b|\breplace\(region:'

allowed=()
while IFS= read -r line; do
    path="${line%%#*}"
    path="${path//[[:space:]]/}"
    [[ -n $path ]] && allowed+=(--glob "!$path")
done < scripts/zero-copy-allowlist

# Comments may name the APIs; only code counts.
if matches="$(rg -n --no-heading -e "$PATTERN" --glob 'Modules/*/Sources/**' ${allowed[@]+"${allowed[@]}"} Modules |
    rg -v '^[^:]+:[0-9]+:\s*//')"; then
    echo "check-zero-copy: CPU pixel access or GPU copy in module sources; keep frames on the GPU or add the file to scripts/zero-copy-allowlist with a reason:" >&2
    echo "$matches" >&2
    exit 1
fi
