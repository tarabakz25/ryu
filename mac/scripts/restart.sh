#!/bin/bash
# Stop the installed Ryu host; the input system relaunches it on the next key.
set -euo pipefail
BINARY="$HOME/Library/Input Methods/Ryu.app/Contents/MacOS/Ryu"
PIDS="$(/usr/bin/pgrep -f "^$BINARY\$" || true)"
if [[ -z "$PIDS" ]]; then
  echo 'Ryu is not running.'
  exit 0
fi
# PIDS holds one pid per line; each must be its own argument.
# shellcheck disable=SC2086
kill $PIDS
echo "Stopped Ryu ($PIDS). It starts again when you next type with it selected."
