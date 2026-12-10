#!/usr/bin/env bash
# Signs the scripts/build.sh app, flow-module, and flow-module-conformance with Developer ID and packages a notarized DMG
# and zip
# (.agents/skills/release/).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/sign.sh [--no-notarize]

Signs copies of build/release/Flow.app, flow-module, and flow-module-conformance (scripts/build.sh) with Developer ID
and Hardened Runtime into build/release/signed/, then packages build/release/Flow-<version>.dmg (signed, notarized,
stapled) and build/release/flow-module-<version>.zip (notarized, both tools), both with Flow.app's version.

  --no-notarize  Sign only

Environment:
  TEAM_ID         Team ID (default: the only Developer ID Application identity in the keychain)
  NOTARY_PROFILE  notarytool keychain profile (default: notary)
USAGE
}

die() {
    echo "sign: $*" >&2
    exit 1
}

notarize=true
case "${1:-}" in
    "") ;;
    --no-notarize) notarize=false ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
esac

cd "$(dirname "$0")/.."
out="build/release"
[[ -d $out/Flow.app ]] || die "$out/Flow.app not found (scripts/build.sh)"
readonly tools=(flow-module flow-module-conformance)
for name in "${tools[@]}"; do
    [[ -f $out/$name ]] || die "$out/$name not found (scripts/build.sh)"
done

# "<sha1> <team>" per valid Developer ID Application identity.
identities="$(security find-identity -v -p codesigning \
    | sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) "Developer ID Application: .*\(([A-Z0-9]{10})\)"$/\1 \2/p')"
team="${TEAM_ID:-$(awk 'END { if (NR == 1) print $2 }' <<<"$identities")}"
[[ -n $team ]] || die "need exactly one Developer ID Application identity, or set TEAM_ID"
identity="$(awk -v t="$team" '$2 == t { print $1; exit }' <<<"$identities")"
[[ -n $identity ]] || die "no Developer ID Application identity for team $team"

app="$out/signed/Flow.app"
signed_tools=()
rm -rf "$out/signed" "$out"/Flow-*.dmg "$out"/flow-module-*.zip
mkdir -p "$out/signed/tools"
ditto "$out/Flow.app" "$app"
for name in "${tools[@]}"; do
    ditto "$out/$name" "$out/signed/tools/$name"
    signed_tools+=("$out/signed/tools/$name")
done

for dir in PlugIns XPCServices Library; do
    [[ ! -e $app/Contents/$dir ]] || die "nested code in Contents/$dir is not signed by this script"
done
# Frameworks, and Helpers/flow (docs/cli.md), whose identifier comes from its embedded Info.plist.
nested=()
for code in "$app"/Contents/Frameworks/* "$app"/Contents/Helpers/*; do
    [[ ! -e $code ]] || nested+=("$code")
done

# Inside out: a bundle's signature seals its nested code.
sign() { codesign --force --sign "$identity" --timestamp --options runtime "$@"; }
for code in "${nested[@]}"; do sign "$code"; done
sign --preserve-metadata=entitlements "$app"
# Without an Info.plist the identifier would be the file name. The runner loads ad hoc signed modules, as Flow.app does.
sign --identifier dev.lanstar.flow-module "$out/signed/tools/flow-module"
sign --identifier dev.lanstar.flow-module-conformance --entitlements packaging/flow-module-conformance.entitlements \
    "$out/signed/tools/flow-module-conformance"

codesign --verify --deep --strict "$app"
for tool in "${signed_tools[@]}"; do
    codesign --verify --strict "$tool"
done
for code in "$app" "${nested[@]}" "${signed_tools[@]}"; do
    info="$(codesign -dv "$code" 2>&1)"
    [[ $info == *'(runtime)'* && $info == *"TeamIdentifier=$team"* ]] \
        || die "not signed by $team with Hardened Runtime: $code"
done
entitlements() { plutil -convert json -o - "$@"; }
[[ $(codesign -d --entitlements - --xml "$app" 2>/dev/null | entitlements -) \
    == $(entitlements Apps/FlowMac/FlowMac.entitlements) ]] \
    || die "entitlements differ from Apps/FlowMac/FlowMac.entitlements: $app"

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
dmg="$out/Flow-$version.dmg"
rm -rf "$out/dmg"
mkdir "$out/dmg"
ditto "$app" "$out/dmg/Flow.app"
ln -s /Applications "$out/dmg/Applications"
# LZMA (macOS 10.15+): a quarter smaller than zlib (UDZO).
hdiutil create -quiet -volname Flow -srcfolder "$out/dmg" -format ULMO "$dmg"
rm -rf "$out/dmg"
codesign --sign "$identity" --timestamp "$dmg"

# The executables at the root, which the formula (packaging/homebrew/flow-module.rb) installs; no AppleDouble files.
zip="$out/flow-module-$version.zip"
ditto -c -k --norsrc --noextattr --noacl "$out/signed/tools" "$zip"

if $notarize; then
    profile="${NOTARY_PROFILE:-notary}"
    notarize() {
        local result
        result="$(xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json)"
        if [[ $(plutil -extract status raw - <<<"$result") != Accepted ]]; then
            xcrun notarytool log "$(plutil -extract id raw - <<<"$result")" --keychain-profile "$profile" >&2 || true
            die "notarization rejected: $1"
        fi
    }
    notarize "$dmg"
    xcrun stapler staple -q "$dmg"
    # Neither a zip nor a bare executable takes a stapled ticket; Gatekeeper looks it up online.
    notarize "$zip"
fi

echo "sign: $dmg, $zip" >&2
