#!/usr/bin/env bash
# Downloaded corpus: real videos for benchmarks, checked against the SHA-256 in corpus.json (docs/benchmark.md#scenarios-and-corpus).
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/fetch-corpus.sh [--force] [--print-sha256] [id...]

Downloads the `url` items of Benchmarks/Corpus/corpus.json (default: all) to Benchmarks/Corpus/.cache/, where
benchmarks find them. `generated` items come from scripts/make-fixtures.sh --bench. Existing files are kept
unless --force or the item's `sha256` changed.

Each download must match the item's `sha256`; otherwise it is deleted. When `extract` is set, the download is a
zip archive and only that file is kept.

  --force         Download again even if the file exists
  --print-sha256  For items whose `sha256` is null: download, print the SHA-256 to record in corpus.json, and keep
                  the download unverified so the next run checks it without downloading again

Exit status: 0 done; 1 a download failed, did not match, or has no sha256, or corpus.json is invalid; 64 usage.
USAGE
}

force=false
print_sha256=false
ids=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force) force=true ;;
        --print-sha256) print_sha256=true ;;
        -h | --help) usage; exit 0 ;;
        -*) usage >&2; exit 64 ;;
        *) ids+=("$1") ;;
    esac
    shift
done

command -v jq >/dev/null || { echo "fetch-corpus: jq not found (brew install jq)" >&2; exit 1; }

root="$(cd "$(dirname "$0")/.." && pwd)"
corpus="$root/Benchmarks/Corpus/corpus.json"
cache="$root/Benchmarks/Corpus/.cache"

# Checks the fields of Benchmarks/Support/Corpus.swift and `license`; file names stay inside Generated/ and .cache/.
problems="$(jq -r '
    def file_name: type == "string" and test("^[^/.][^/]*$");
    (if .schemaVersion == 1 then empty else "schemaVersion must be 1" end),
    (.items | map(.id) | group_by(.)[] | select(length > 1) | "\(.[0]): duplicate id"),
    (.items[] | (.id // "?") as $id
        | if (.id | type) != "string" or .id == "" then "an item has no id"
          elif has("generated") == has("url") then "\($id): needs exactly one of generated and url"
          elif has("generated") then
              if (.generated | file_name | not) then "\($id): generated must be a file name"
              elif has("sha256") or has("extract") then "\($id): sha256 and extract are for url items"
              else empty end
          elif (.url | type) != "string" or (.url | test("^https://.*/[^/.][^/]*$") | not) then
              "\($id): url must be https and end in a file name"
          elif has("sha256") | not then "\($id): sha256 is required (null until recorded)"
          elif .sha256 != null and ((.sha256 | type) != "string" or (.sha256 | test("^[0-9a-f]{64}$") | not)) then
              "\($id): sha256 must be 64 lowercase hex digits"
          elif has("extract") and (.extract | file_name | not) then "\($id): extract must be a file name"
          elif (.license | type) != "string" then "\($id): license is required"
          else empty end)
' "$corpus")" || { echo "fetch-corpus: cannot read corpus.json" >&2; exit 1; }
if [[ -n $problems ]]; then
    echo "fetch-corpus: invalid corpus.json:" >&2
    echo "$problems" >&2
    exit 1
fi

# One line per item: kind, id, url, sha256 (empty when null), extract (empty when unset). The separator is not
# whitespace, so `read` keeps empty fields.
items="$(jq -r --args '
    .items as $all
    | (if $ARGS.positional == [] then [$all[] | select(has("url")) | .id] else $ARGS.positional end)[]
    | . as $id
    | ($all | map(select(.id == $id)) | first) as $item
    | if $item == null then ["missing", $id]
      elif $item | has("generated") then ["generated", $id]
      else ["url", $id, $item.url, $item.sha256 // "", $item.extract // ""] end
    | join("\u001f")
' "${ids[@]+"${ids[@]}"}" <"$corpus")" || { echo "fetch-corpus: cannot read corpus.json" >&2; exit 1; }

mkdir -p "$cache"

fetch() {
    local id="$1" url="$2" sha256="$3" extract="$4"
    local target="$cache/${extract:-${url##*/}}"
    # Unverified until its SHA-256 matches; kept apart from `target`, which benchmarks trust.
    local download="$cache/${url##*/}.download"
    if [[ -z $sha256 && $print_sha256 == false ]]; then
        echo "fetch-corpus: $id has no sha256 in corpus.json; run with --print-sha256 to compute it" >&2
        exit 1
    fi
    # The `sha256` that `target` was verified against; a changed `sha256` fetches again.
    local verified="$target.sha256"
    if [[ $force == true ]]; then
        rm -f "$download"
    fi
    if [[ $force == false && -f $target && -n $sha256 && "$(cat "$verified" 2>/dev/null)" == "$sha256" ]]; then
        echo "skip $id"
        return
    fi
    rm -f "$target" "$verified"
    if [[ ! -f $download ]]; then
        echo "download $id: $url"
        # Resumes an interrupted download; a bad resume fails the SHA-256 check below.
        curl -fL --retry 3 --progress-bar -C - -o "$download.part" "$url" ||
            { echo "fetch-corpus: $id: download failed; run again to resume" >&2; exit 1; }
        mv "$download.part" "$download"
    fi
    local actual
    actual="$(shasum -a 256 "$download" | cut -d ' ' -f 1)"
    if [[ -z $sha256 ]]; then
        echo "$id sha256 $actual (unverified; record it in corpus.json and run again)"
        return
    fi
    if [[ $actual != "$sha256" ]]; then
        rm -f "$download"
        echo "fetch-corpus: $id: SHA-256 $actual does not match corpus.json ($sha256); deleted the download" >&2
        exit 1
    fi
    if [[ -n $extract ]]; then
        unzip -p "$download" "$extract" >"$target.part" ||
            { rm -f "$target.part"; echo "fetch-corpus: $id: cannot extract $extract" >&2; exit 1; }
        mv "$target.part" "$target"
        rm "$download"
    else
        mv "$download" "$target"
    fi
    echo "$sha256" >"$verified"
    echo "fetched $id"
}

while IFS=$'\x1f' read -r kind id url sha256 extract; do
    case "$kind" in
        missing) echo "fetch-corpus: $id is not in corpus.json" >&2; exit 1 ;;
        generated) echo "fetch-corpus: $id is generated; run scripts/make-fixtures.sh --bench" >&2; exit 1 ;;
        url) fetch "$id" "$url" "$sha256" "$extract" ;;
    esac
done <<<"$items"
