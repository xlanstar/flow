#!/usr/bin/env bash
# Checks that Packages/ModuleSDK/VERSION is SemVer whose major is FLOW_MODULE_ABI_MAJOR of flow_module.h
# (docs/architecture/modules.md#外部模組), that flow-module's templates depend on that version, and that the SDK's
# LICENSE and NOTICE, which its mirror publishes, equal the repository's, and its Shader ABI headers FlowMetal's. Run by
# prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly VERSION_FILE=Packages/ModuleSDK/VERSION
readonly HEADER=Packages/ModuleSDK/Sources/FlowModuleABI/include/flow_module.h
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

for file in LICENSE NOTICE; do
    if ! cmp -s "$file" "Packages/ModuleSDK/$file"; then
        echo "check-sdk-version: Packages/ModuleSDK/$file differs from $file" >&2
        exit 1
    fi
done

readonly SHADERS=Modules/Metal/Shaders/Include/Flow
readonly SDK_SHADERS=Packages/ModuleSDK/Shaders/Include/Flow
for file in "$SHADERS"/* "$SDK_SHADERS"/*; do
    name="${file##*/}"
    if ! cmp -s "$SHADERS/$name" "$SDK_SHADERS/$name"; then
        echo "check-sdk-version: $SDK_SHADERS/$name differs from $SHADERS/$name" >&2
        exit 1
    fi
done

template="$(sed -nE 's/^ *static let sdkVersion = "([^"]*)"$/\1/p' "$TEMPLATE")"
if [[ $template != "$version" ]]; then
    echo "check-sdk-version: sdkVersion ${template:-(none)} of $TEMPLATE differs from $VERSION_FILE $version" >&2
    exit 1
fi
