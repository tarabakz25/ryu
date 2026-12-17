#!/bin/bash
# Bump the version everywhere it is written, from VERSION.
#   scripts/bump-version.sh patch|minor|major   next version
#   scripts/bump-version.sh 1.2.3               an exact version
# Updates VERSION, the Cargo crates and Cargo.lock, mac/packaging/Info.plist
# (CFBundleShortVersionString, and CFBundleVersion + 1) and python/pyproject.toml
# with python/uv.lock. Prints the new version. Commits nothing.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
CURRENT="$(tr -d '[:space:]' < VERSION)"
[[ "$CURRENT" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || { echo "VERSION is not X.Y.Z: $CURRENT" >&2; exit 1; }
MAJOR="${BASH_REMATCH[1]}" MINOR="${BASH_REMATCH[2]}" PATCH="${BASH_REMATCH[3]}"
case "${1:-}" in
  major) NEXT="$((MAJOR + 1)).0.0" ;;
  minor) NEXT="$MAJOR.$((MINOR + 1)).0" ;;
  patch) NEXT="$MAJOR.$MINOR.$((PATCH + 1))" ;;
  [0-9]*.[0-9]*.[0-9]*) NEXT="$1" ;;
  *) echo "usage: $0 patch|minor|major|X.Y.Z" >&2; exit 2 ;;
esac
[[ "$NEXT" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not X.Y.Z: $NEXT" >&2; exit 2; }
export NEXT

printf '%s\n' "$NEXT" > VERSION

# Cargo: each crate's own version, the path dependency on ryu-core, and the lockfile.
perl -0pi -e 's/(\[package\]\nname = "[^"]+"\nversion = ")[^"]+"/${1}$ENV{NEXT}"/' \
  crates/ryu-core/Cargo.toml crates/ryu-cli/Cargo.toml
perl -pi -e 's/(ryu-core = \{ version = ")[^"]+"/${1}$ENV{NEXT}"/' crates/ryu-cli/Cargo.toml
perl -0pi -e 's/(\nname = "ryu(?:-core)?"\nversion = ")[^"]+"/${1}$ENV{NEXT}"/g' Cargo.lock

# macOS app: marketing version, and a build number that only goes up.
PLIST=mac/packaging/Info.plist
BUILD="$(perl -ne 'print $1 if /<key>CFBundleVersion<\/key><string>(\d+)<\/string>/' "$PLIST")"
[[ -n "$BUILD" ]] || { echo "CFBundleVersion not found in $PLIST" >&2; exit 1; }
export BUILD=$((BUILD + 1))
perl -pi -e 's/(<key>CFBundleShortVersionString<\/key><string>)[^<]*/${1}$ENV{NEXT}/;
             s/(<key>CFBundleVersion<\/key><string>)\d+/${1}$ENV{BUILD}/' "$PLIST"

# Python data tools.
perl -0pi -e 's/(\[project\]\nname = "ryu-data"\nversion = ")[^"]+"/${1}$ENV{NEXT}"/' python/pyproject.toml
perl -0pi -e 's/(\nname = "ryu-data"\nversion = ")[^"]+"/${1}$ENV{NEXT}"/' python/uv.lock

# Every file must have changed, or a pattern no longer matches its file.
for file in crates/ryu-core/Cargo.toml crates/ryu-cli/Cargo.toml Cargo.lock python/pyproject.toml python/uv.lock; do
  grep -q "\"$NEXT\"" "$file" || { echo "version not updated in $file" >&2; exit 1; }
done
grep -q "<string>$NEXT</string>" "$PLIST" || { echo "version not updated in $PLIST" >&2; exit 1; }
echo "$NEXT"
