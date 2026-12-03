#!/usr/bin/env bash
# Bumps the version, moves the CHANGELOG.md [Unreleased] entries into the new version, commits, and tags
# (.agents/skills/release/).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/release.sh [major | minor | patch]

Without an argument, prints the current version.

  major, minor  on main
  patch         on release/<major>.<minor>

Sets MARKETING_VERSION in project.yml, moves the CHANGELOG.md [Unreleased] entries into
"## [<version>] - <date>" (the empty ### headings stay under [Unreleased]), commits
"chore(release): v<version>", and creates the annotated tag v<version>. Does not push;
pushing the tag starts the Release workflow.
USAGE
}

die() {
    echo "release: $*" >&2
    exit 1
}

cd "$(dirname "$0")/.."
current="$(sed -nE 's/^ +MARKETING_VERSION: ([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' project.yml)"
[[ -n $current ]] || die "MARKETING_VERSION not found in project.yml"
if [[ $# -eq 0 ]]; then
    echo "$current"
    exit 0
fi
[[ $# -eq 1 ]] || { usage >&2; exit 64; }

IFS=. read -r major minor patch <<<"$current"
case "$1" in
    major) branch=main; next="$((major + 1)).0.0" ;;
    minor) branch=main; next="$major.$((minor + 1)).0" ;;
    patch) branch="release/$major.$minor"; next="$major.$minor.$((patch + 1))" ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
esac
# Patches never come from main: it may hold unreleased features.
[[ $(git branch --show-current) == "$branch" ]] || die "$1 releases are cut on $branch"
[[ -z $(git status --porcelain) ]] || die "working tree is not clean"
tag="v$next"
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "$tag already exists"

# Exit 2: no [Unreleased] section; exit 3: no entries.
# shellcheck disable=SC2016 # - awk program; $ refers to awk fields
changelog='
BEGIN { n = 0 }  # body[0]: entries before the first ### heading
function trim(s) { sub(/^[ \t\n]+/, "", s); sub(/[ \t\n]+$/, "", s); return s }
function flush(  i, b) {
    printf "## [Unreleased]\n"
    for (i = 1; i <= n; i++) printf "\n%s\n", head[i]
    printf "\n## [%s] - %s\n", version, date
    for (i = 0; i <= n; i++) {
        b = trim(body[i])
        if (b == "") continue
        found = 1
        printf "\n%s%s\n", (i ? head[i] "\n\n" : ""), b
    }
}
state == 0 && $0 == "## [Unreleased]" { state = 1; next }
state == 1 && /^## / { flush(); print ""; state = 2 }
state == 1 && /^### / { head[++n] = $0; next }
state == 1 { body[n] = body[n] $0 "\n"; next }
{ print }
END {
    if (state == 1) flush()
    if (state == 0) exit 2
    if (!found) exit 3
}'
updated="$(awk -v version="$next" -v date="$(date +%F)" "$changelog" CHANGELOG.md)" || case $? in
    2) die "CHANGELOG.md has no \"## [Unreleased]\" section" ;;
    3) die "CHANGELOG.md [Unreleased] has no entries" ;;
    *) die "cannot update CHANGELOG.md" ;;
esac

printf '%s\n' "$updated" >CHANGELOG.md
sed -i '' -E "s/^( +MARKETING_VERSION: ).*/\1$next/" project.yml
git commit -q -m "chore(release): $tag" -- project.yml CHANGELOG.md
git tag -a "$tag" -m "Flow $tag"

echo "release: tagged $tag; build and publish with: git push origin $branch $tag" >&2
