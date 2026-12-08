#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building release binary (alfred-pi)..."
swift build -c release --product alfred-pi

BIN_SRC="$ROOT_DIR/.build/release/alfred-pi"
BIN_DST="$ROOT_DIR/workflow/ui.alfredui/bin/alfred-pi"

mkdir -p "$(dirname "$BIN_DST")"
rm -f "$BIN_DST"
cp "$BIN_SRC" "$BIN_DST"
chmod +x "$BIN_DST"
chmod +x "$ROOT_DIR/workflow/ui.alfredui/scripts/ui.sh" "$ROOT_DIR/workflow/ui.alfredui/scripts/pulse.sh"

echo "==> Validating workflow manifests..."
plutil -lint "$ROOT_DIR/workflow/info.plist"
python3 -m json.tool "$ROOT_DIR/workflow/ui.alfredui/ui.json" >/dev/null

echo "==> Build complete: $BIN_DST"
