#!/bin/bash
# Publish the files Ryu.app is built from, which are not in git, as a release of
# their own, for the release workflow to build the app from.
#   mac/scripts/publish-data.sh data-N
# Uploads mozc.tar.gz (the Mozc dictionary_oss files), table.ryu, params.json and
# english-frequency.tsv as a prerelease that never becomes the latest release,
# then writes the tag to mac/packaging/data-release and the checksums to
# mac/packaging/data.sha256: commit both. The sources are the same as
# build-app.sh's (RYU_MOZC, RYU_TABLE, RYU_PARAMS, RYU_ENGLISH).
# A published tag is never replaced: for new data, use the next N.
set -euo pipefail
MAC="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$MAC/.." && pwd)"
TAG="${1:-}"
[[ "$TAG" =~ ^data-[0-9]+$ ]] || { echo "usage: $0 data-N" >&2; exit 2; }
MOZC="${RYU_MOZC:-$ROOT/data/mozc}"
TABLE="${RYU_TABLE:-$ROOT/data/trained/edu400k-r0.02.ryu}"
PARAMS="${RYU_PARAMS:-$ROOT/data/params-rust.json}"
ENGLISH="${RYU_ENGLISH:-$ROOT/../my-ime/resources/english-frequency.tsv}"
for file in "$MOZC/id.def" "$MOZC/README.txt" "$MOZC/connection_single_column.txt" "$TABLE" "$PARAMS" "$ENGLISH"; do
  [[ -f "$file" ]] || { echo "missing $file" >&2; exit 1; }
done
if gh release view "$TAG" >/dev/null 2>&1; then
  echo "$TAG already exists; use the next number" >&2
  exit 1
fi
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
COPYFILE_DISABLE=1 tar -czf "$STAGE/mozc.tar.gz" -C "$(dirname "$MOZC")" \
  --exclude '.*' "$(basename "$MOZC")"
cp "$TABLE" "$STAGE/table.ryu"
cp "$PARAMS" "$STAGE/params.json"
cp "$ENGLISH" "$STAGE/english-frequency.tsv"
(cd "$STAGE" && shasum -a 256 mozc.tar.gz table.ryu params.json english-frequency.tsv) > "$STAGE/data.sha256"
NOTES="Ryu.app を作るためのデータ（git の外にあるもの）。リリースのワークフローが使う。
- mozc.tar.gz: Mozc OSS 辞書 dictionary_oss（ライセンスは中の README.txt）
- table.ryu, params.json: 候補の並べ替えの表（出典とライセンスは mac/packaging/table-NOTICE.txt）
- english-frequency.tsv: 英語の頻度表（CC BY-SA 4.0、mac/packaging/english-frequency-LICENSE.txt）"
gh release create "$TAG" --title "${TAG}（Ryu.app のデータ）" --notes "$NOTES" --prerelease --latest=false \
  "$STAGE/mozc.tar.gz" "$STAGE/table.ryu" "$STAGE/params.json" "$STAGE/english-frequency.tsv"
cp "$STAGE/data.sha256" "$MAC/packaging/data.sha256"
echo "$TAG" > "$MAC/packaging/data-release"
echo "Published $TAG. Commit mac/packaging/data-release and mac/packaging/data.sha256."
