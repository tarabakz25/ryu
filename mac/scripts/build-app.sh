#!/bin/bash
# Build mac/dist/Ryu.app (ad-hoc signed). Does not install or change input sources.
#   RYU_MOZC    Mozc dictionary_oss directory   (default: data/mozc)
#   RYU_TABLE   pair table                       (default: data/trained/edu400k-r0.02.ryu)
#   RYU_PARAMS  ranking parameters               (default: data/params-rust.json)
#   RYU_ENGLISH English word frequencies, CC BY-SA 4.0 (default: ../my-ime/resources/english-frequency.tsv;
#               optional: without it only packaging/english-terms.txt is recognized)
#   RYU_UNIVERSAL=1 build for both Apple silicon and Intel (the release build does)
set -euo pipefail
MAC="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$MAC/.." && pwd)"
MOZC="${RYU_MOZC:-$ROOT/data/mozc}"
TABLE="${RYU_TABLE:-$ROOT/data/trained/edu400k-r0.02.ryu}"
PARAMS="${RYU_PARAMS:-$ROOT/data/params-rust.json}"
ENGLISH="${RYU_ENGLISH:-$ROOT/../my-ime/resources/english-frequency.tsv}"
cd "$MAC"
ARCHS=()
[[ "${RYU_UNIVERSAL:-}" == 1 ]] && ARCHS=(--arch arm64 --arch x86_64)
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"
mkdir -p dist
DICT="$MAC/dist/ryu.dict"
if [[ ! -f "$DICT" || -n "$(find "$MOZC" -newer "$DICT" -name '*.txt' -o -newer "$DICT" -name id.def)" ]]; then
  "$BIN/ryu-mac" build-dict "$MOZC" "$DICT"
fi
for file in "$TABLE" "$PARAMS"; do
  [[ -f "$file" ]] || { echo "missing $file" >&2; exit 1; }
done
STAGE="$(mktemp -d "$MAC/dist/.ryu-build.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Ryu.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/licenses"
cp packaging/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/RyuIME" "$APP/Contents/MacOS/Ryu"
cp "$DICT" "$APP/Contents/Resources/ryu.dict"
cp "$TABLE" "$APP/Contents/Resources/table.ryu"
cp "$PARAMS" "$APP/Contents/Resources/params.json"
cp "$MOZC/README.txt" "$APP/Contents/Resources/licenses/Mozc-dictionary_oss-README.txt"
cp packaging/table-NOTICE.txt "$APP/Contents/Resources/licenses/table.txt"
cp packaging/english-terms.txt "$APP/Contents/Resources/english-terms.txt"
if [[ -f "$ENGLISH" ]]; then
  cp "$ENGLISH" "$APP/Contents/Resources/english-frequency.tsv"
  cp packaging/english-frequency-LICENSE.txt "$APP/Contents/Resources/licenses/english-frequency.txt"
else
  echo "warning: $ENGLISH not found; only packaging/english-terms.txt is bundled" >&2
fi
/usr/bin/plutil -lint "$APP/Contents/Info.plist" >/dev/null
/usr/bin/codesign --force --sign - "$APP"
/usr/bin/codesign --verify --strict "$APP"
rm -rf "$MAC/dist/Ryu.app"
mv "$APP" "$MAC/dist/Ryu.app"
printf 'Built %s (%s)\n' "$MAC/dist/Ryu.app" "$(du -sh "$MAC/dist/Ryu.app" | cut -f1)"
