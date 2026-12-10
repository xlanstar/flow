#!/usr/bin/env bash
# Checks that Packages/ModuleSDK/VERSION is SemVer whose major is FLOW_MODULE_ABI_MAJOR of SDK/abi/flow_module.h
# (docs/architecture/modules.md#外部模組), that flow-module's templates depend on that version, and that each copy in
# SDK/copies.txt equals its source (docs/architecture/modules.md#sdk). Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly VERSION_FILE=Packages/ModuleSDK/VERSION
readonly HEADER=SDK/abi/flow_module.h
readonly TEMPLATE=Packages/ModuleTools/Sources/FlowModuleCLI/ModuleTemplate.swift

version="$(<"$VERSION_FILE")"
if [[ ! $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "check-sdk-version: $VERSION_FILE must be MAJOR.MINOR.PATCH (found: $version)" >&2
    exit 1
fi
major="${BASH_REMATCH[1]}"

abi="$(sed -nE 's/^#define FLOW_MODULE_ABI_MAJOR ([0-9]+)$/\1/p' "$HEADER")"
if [[ -z $abi ]]; then
    echo "check-sdk-version: $HEADER lacks #define FLOW_MODULE_ABI_MAJOR" >&2
    exit 1
fi
if [[ $major != "$abi" ]]; then
    echo "check-sdk-version: $VERSION_FILE major $major differs from FLOW_MODULE_ABI_MAJOR $abi" >&2
    exit 1
fi

while read -r source arrow copy; do
    [[ -z $source || $source == \#* ]] && continue
    if [[ $arrow != "->" || -z $copy || ! -e $source ]]; then
        echo "check-sdk-version: bad line in SDK/copies.txt: $source $arrow $copy" >&2
        exit 1
    fi
    if [[ -d $source ]]; then
        diff -rq -x ".*" "$source" "$copy" >/dev/null 2>&1 && continue
    else
        cmp -s "$source" "$copy" && continue
    fi
    echo "check-sdk-version: $copy differs from $source; edit $source, then run scripts/sync-sdk-copies.sh" >&2
    exit 1
done <SDK/copies.txt

template="$(sed -nE 's/^ *static let sdkVersion = "([^"]*)"$/\1/p' "$TEMPLATE")"
if [[ $template != "$version" ]]; then
    echo "check-sdk-version: sdkVersion ${template:-(none)} of $TEMPLATE differs from $VERSION_FILE $version" >&2
    exit 1
fi
