#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR="${1:-$PWD/build/prototype}"
OUT_FILE="$OUT_DIR/ios-watch-prototype.png"
mkdir -p "$OUT_DIR"

CHROME_BIN=""
for candidate in \
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
  "/Applications/Chromium.app/Contents/MacOS/Chromium" \
  "$(command -v google-chrome 2>/dev/null || true)" \
  "$(command -v chromium 2>/dev/null || true)"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    CHROME_BIN="$candidate"
    break
  fi
done

if [[ -z "$CHROME_BIN" ]]; then
  echo "error: Chrome/Chromium not found. Install Google Chrome to render IOS-WATCH-PROTOTYPE.html." >&2
  exit 1
fi

TMP_PROFILE="$(mktemp -d /tmp/sshmon-chrome-proto.XXXXXX)"
trap 'rm -rf "$TMP_PROFILE"' EXIT

"$CHROME_BIN" \
  --headless=new \
  --disable-gpu \
  --no-sandbox \
  --hide-scrollbars \
  --user-data-dir="$TMP_PROFILE" \
  --force-device-scale-factor=2 \
  --window-size=2280,1900 \
  --screenshot="$OUT_FILE" \
  "file://$PWD/IOS-WATCH-PROTOTYPE.html"

ls -lh "$OUT_FILE"
printf 'Prototype rendered: %s\n' "$OUT_FILE"
