#!/usr/bin/env bash
# Generates Flow.xcodeproj from project.yml with XcodeGen (development tool only; never shipped).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/generate-project.sh [--lsp] [--help]

Writes Flow.xcodeproj (git-ignored) in the repository root from project.yml.
Requires XcodeGen (brew install xcodegen); the expected version is in .tool-versions.

  --lsp  Also writes buildServer.json (git-ignored) so sourcekit-lsp reads the FlowMac
         build settings; requires xcode-build-server. Run build-for-testing once afterwards
         to index the app and package tests. scripts/lsp-build-server.py limits it to the
         Sources/ and Tests/ the scheme builds, so sourcekit-lsp serves manifests, plugins,
         and Benchmarks/ with SwiftPM (trust Benchmarks/ when prompted for its config).

Build from the command line (the Metal build tool plugin needs trust in Xcode,
or -skipPackagePluginValidation):

  xcodebuild -scheme FlowMac -configuration Debug -skipPackagePluginValidation build-for-testing
USAGE
}

lsp=false
for arg in "$@"; do
    case "$arg" in
        --lsp) lsp=true ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 64 ;;
    esac
done

command -v xcodegen >/dev/null || { echo "generate-project: xcodegen not found (brew install xcodegen)" >&2; exit 1; }
if $lsp; then
    command -v xcode-build-server >/dev/null \
        || { echo "generate-project: xcode-build-server not found (brew install xcode-build-server)" >&2; exit 1; }
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

expected="$(awk '$1 == "xcodegen" { print $2 }' .tool-versions)"
actual="$(xcodegen --version | awk '{ print $NF }')"
if [[ -n $expected && $actual != "$expected" ]]; then
    echo "generate-project: warning: xcodegen $actual, .tool-versions pins $expected" >&2
fi

xcodegen generate --spec project.yml --project "$root" --quiet
echo "generated Flow.xcodeproj" >&2

if $lsp; then
    xcode-build-server config -project Flow.xcodeproj -scheme FlowMac >/dev/null
    python3 - "$root" <<'PY'
import json, sys
path = f"{sys.argv[1]}/buildServer.json"
config = json.load(open(path))
config["argv"] = [f"{sys.argv[1]}/scripts/lsp-build-server.py", *config["argv"]]
json.dump(config, open(path, "w"), indent="\t")
PY
    echo "generated buildServer.json" >&2
fi
