#!/usr/bin/env bash
# Installs this checkout with Homebrew through the release's Cask (packaging/homebrew/flow.rb) from a local tap.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/install.sh

Builds Flow.app (scripts/build.sh), packages build/release/Flow-local.dmg, and installs it with the release's Cask
from the local tap local/flow: Flow.app in /Applications, flow on the PATH. Reinstalls when already installed.
The Cask version is <version>,<commit> (brew info --cask local/flow/flow); "-dirty" marks uncommitted changes.

Uninstall with brew uninstall --cask local/flow/flow.
USAGE
}

die() {
    echo "install: $*" >&2
    exit 1
}

case "${1:-}" in
    "") ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
esac

cd "$(dirname "$0")/.."
command -v brew >/dev/null || die "Homebrew not found"
# No auto-update or cleanup of the user's other packages, as brew install does by default.
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1

tap="local/flow"
cask="$tap/flow"

scripts/build.sh

out="build/release"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$out/Flow.app/Contents/Info.plist")"
commit="$(git rev-parse --short HEAD)"
# Untracked files count too: a new source file is built before it is committed.
[[ -z $(git status --porcelain) ]] || commit+="-dirty"

# A disk image like the release's, so the Cask installs the same way.
dmg="$PWD/$out/Flow-local.dmg"
rm -rf "$out/dmg" "$dmg"
mkdir "$out/dmg"
ditto "$out/Flow.app" "$out/dmg/Flow.app"
hdiutil create -quiet -volname Flow -srcfolder "$out/dmg" -format ULMO "$dmg"
rm -rf "$out/dmg"
sha256="$(shasum -a 256 "$dmg" | cut -d' ' -f1)"

tapdir="$(brew --repository)/Library/Taps/local/homebrew-flow"
[[ -d $tapdir ]] || brew tap-new --no-git "$tap" >/dev/null
mkdir -p "$tapdir/Casks"
# The release's Cask without its header comment, from the local disk image.
sed -e '1,/^cask /{/^#/d;}' \
    -e "s/@VERSION@/$version,$commit/" \
    -e "s/@SHA256@/$sha256/" \
    -e "s|^  url .*|  url \"file://${dmg// /%20}\"|" \
    packaging/homebrew/flow.rb >"$tapdir/Casks/flow.rb"
! grep -n '@[A-Z0-9_]*@' "$tapdir/Casks/flow.rb" || die "the Cask has a placeholder left"

# The URL stays the same across builds; a cached image from an earlier build would fail the checksum.
rm -f "$(brew --cache --cask "$cask")"
if brew list --cask "$cask" >/dev/null 2>&1; then
    brew reinstall --cask "$cask"
else
    brew install --cask "$cask"
fi

# Ad hoc signed and not notarized: Gatekeeper refuses it once quarantined.
cli="$(readlink "$(brew --prefix)/bin/flow")"
app="${cli%/Contents/Helpers/flow}"
xattr -dr com.apple.quarantine "$app"
echo "install: $app, $(brew --prefix)/bin/flow ($version,$commit)" >&2
