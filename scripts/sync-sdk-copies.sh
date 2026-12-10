#!/usr/bin/env bash
# Replaces each copy in SDK/copies.txt with its source (docs/architecture/modules.md#sdk).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

while read -r source arrow copy; do
    [[ -z $source || $source == \#* ]] && continue
    if [[ $arrow != "->" || -z $copy || ! -e $source ]]; then
        echo "sync-sdk-copies: bad line in SDK/copies.txt: $source $arrow $copy" >&2
        exit 1
    fi
    rm -rf "$copy"
    mkdir -p "$(dirname "$copy")"
    cp -R "$source" "$copy"
done <SDK/copies.txt
