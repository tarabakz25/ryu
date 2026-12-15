#!/bin/bash
# Copy dist/Ryu.app to this user's Input Methods. Never selects an input source.
set -euo pipefail
MAC="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$MAC/dist/Ryu.app"
DESTINATION="$HOME/Library/Input Methods/Ryu.app"
IDENTIFIER=dev.ryu.inputmethod.Ryu
[[ -d "$SOURCE" ]] || { echo 'Run mac/scripts/build-app.sh first.' >&2; exit 1; }
/usr/bin/codesign --verify --strict "$SOURCE"
mkdir -p "$HOME/Library/Input Methods"
if [[ -e "$DESTINATION" ]]; then
  FOUND="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$DESTINATION/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$FOUND" != "$IDENTIFIER" ]]; then
    echo "Refusing to replace an unrecognized app: $DESTINATION" >&2
    exit 1
  fi
  rm -rf "$DESTINATION"
fi
/usr/bin/ditto "$SOURCE" "$DESTINATION"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DESTINATION"
echo "Installed $DESTINATION"
echo 'Add it in System Settings → Keyboard → Text Input → Edit → + → Japanese → Ryu (log out and in if it is not listed).'
echo 'After reinstalling, run mac/scripts/restart.sh so the running copy is replaced.'
