#!/usr/bin/env bash
# Checks that every Package.swift but the module templates in SDK/ carries the same shared Swift settings block and that
# project.yml enables the same upcoming features (docs/architecture/packages.md#boundary-rules), and that the FlowMac scheme
# lists every package test target (build-for-testing gives sourcekit-lsp their compile flags). Run by prek.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

readonly MARKER="// Same in every Flow package and the app target (project.yml); keep in sync."

# The block from the marker to the end of the file.
block() { sed -n "\|^$MARKER\$|,\$p" "$1"; }

status=0
reference=""
reference_file=""
while IFS= read -r manifest; do
    current="$(block "$manifest")"
    if [[ -z $current ]]; then
        echo "check-settings: $manifest lacks the shared settings block" >&2
        status=1
        continue
    fi
    if [[ -z $reference ]]; then
        reference="$current"
        reference_file="$manifest"
    elif [[ $current != "$reference" ]]; then
        echo "check-settings: $manifest differs from $reference_file:" >&2
        diff <(echo "$reference") <(echo "$current") >&2 || true
        status=1
    fi
done < <(git ls-files '*Package.swift' ':!:SDK/')

# MemberImportVisibility → SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY: YES
while IFS= read -r feature; do
    setting="SWIFT_UPCOMING_FEATURE_$(echo "$feature" | sed -E 's/([a-z0-9])([A-Z])/\1_\2/g' | tr '[:lower:]' '[:upper:]')"
    if ! grep -Eq "^\s+$setting: YES$" project.yml; then
        echo "check-settings: project.yml lacks $setting: YES (enableUpcomingFeature(\"$feature\"))" >&2
        status=1
    fi
done < <(echo "$reference" | sed -nE 's/.*enableUpcomingFeature\("([A-Za-z]+)"\).*/\1/p')

if echo "$reference" | grep -q 'treatAllWarnings(as: .error)' && ! grep -Eq '^\s+SWIFT_TREAT_WARNINGS_AS_ERRORS: YES$' project.yml; then
    echo "check-settings: project.yml lacks SWIFT_TREAT_WARNINGS_AS_ERRORS: YES" >&2
    status=1
fi

# .testTarget(name: "FlowUITests" in Packages/UI/Package.swift → `- package: UI/FlowUITests` in project.yml.
while IFS= read -r manifest; do
    package="$(basename "$(dirname "$manifest")")"
    while IFS= read -r target; do
        if ! grep -Eq "^\s+- package: $package/$target$" project.yml; then
            echo "check-settings: project.yml scheme FlowMac lacks test target $package/$target" >&2
            status=1
        fi
    done < <(tr -d '\n' <"$manifest" | grep -oE '\.testTarget\(\s*name: "[A-Za-z]+"' | sed -E 's/.*"([A-Za-z]+)"/\1/')
done < <(git ls-files 'Packages/*/Package.swift' 'Modules/*/Package.swift')

exit "$status"
