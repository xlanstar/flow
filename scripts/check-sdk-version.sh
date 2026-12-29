#!/usr/bin/env bash
# Checks that each SDK's VERSION is SemVer whose major is FLOW_MODULE_ABI_MAJOR of SDK/abi/flow_module.h
# (docs/architecture/modules.md#external-modules), that the templates in SDK/, flow-module, and the Rust SDK's crates depend on or
# carry that version, and that each copy in SDK/copies.txt equals its source (docs/architecture/modules.md#sdk). Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly HEADER=SDK/abi/flow_module.h
readonly TEMPLATE=Packages/ModuleTools/Sources/FlowModuleCLI/ModuleTemplate.swift
# Each SDK's VERSION, and what the template lines that depend on it contain.
readonly SDKS=("Packages/ModuleSDK/VERSION github.com/xlanstar/flow-module-sdk" "SDK/rust/VERSION flow-module-sdk =")
readonly RUST_WORKSPACE=SDK/rust/Cargo.toml
readonly SWIFT_VERSION_FILE=Packages/ModuleSDK/VERSION

abi="$(sed -nE 's/^#define FLOW_MODULE_ABI_MAJOR ([0-9]+)$/\1/p' "$HEADER")"
if [[ -z $abi ]]; then
    echo "check-sdk-version: $HEADER lacks #define FLOW_MODULE_ABI_MAJOR" >&2
    exit 1
fi

for file in Packages/ModuleSDK/VERSION SDK/*/VERSION; do
    [[ -e $file ]] || continue
    version="$(<"$file")"
    if [[ ! $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
        echo "check-sdk-version: $file must be MAJOR.MINOR.PATCH (found: $version)" >&2
        exit 1
    fi
    if [[ ${BASH_REMATCH[1]} != "$abi" ]]; then
        echo "check-sdk-version: $file major ${BASH_REMATCH[1]} differs from FLOW_MODULE_ABI_MAJOR $abi" >&2
        exit 1
    fi
done

for sdk in "${SDKS[@]}"; do
    read -r file needle <<<"$sdk"
    version="$(<"$file")"
    lines="$(grep -rnF --exclude-dir=.build --exclude-dir=.swiftpm --exclude-dir=target "$needle" SDK/*-template SDK/*/template || true)"
    if [[ -z $lines ]]; then
        echo "check-sdk-version: no template in SDK/ depends on $needle" >&2
        exit 1
    fi
    while IFS= read -r line; do
        found="$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"${line#*:*:}" | sort -u | xargs)"
        if [[ $found != "$version" ]]; then
            echo "check-sdk-version: ${line%%:*} depends on ${found:-no version} of $needle, not $file $version" >&2
            exit 1
        fi
    done <<<"$lines"
done

# The crates' version and their dependencies on each other.
version="$(<SDK/rust/VERSION)"
found="$(grep -oE 'version = "=?[0-9]+\.[0-9]+\.[0-9]+"' "$RUST_WORKSPACE" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -u | xargs)"
if [[ $found != "$version" ]]; then
    echo "check-sdk-version: $RUST_WORKSPACE has versions ${found:-(none)}, not SDK/rust/VERSION $version" >&2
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

for pair in "swiftSDKVersion $SWIFT_VERSION_FILE" "rustSDKVersion SDK/rust/VERSION"; do
    read -r name file <<<"$pair"
    version="$(<"$file")"
    template="$(sed -nE "s/^ *static let $name = \"([^\"]*)\"\$/\\1/p" "$TEMPLATE")"
    if [[ $template != "$version" ]]; then
        echo "check-sdk-version: $name ${template:-(none)} of $TEMPLATE differs from $file $version" >&2
        exit 1
    fi
done
