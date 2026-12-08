#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :version' "$ROOT_DIR/workflow/info.plist")}"

if [[ -n "${1:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :version $VERSION" "$ROOT_DIR/workflow/info.plist"
fi

"$ROOT_DIR/scripts/build.sh"

mkdir -p "$ROOT_DIR/dist"
OUT_FILE="$ROOT_DIR/dist/Alfred-AI-Pi-${VERSION}.alfredworkflow"
rm -f "$OUT_FILE"

echo "==> Packaging $OUT_FILE..."
(
    cd "$ROOT_DIR/workflow"
    zip -r -q "$OUT_FILE" . -x '*.DS_Store'
)

echo "==> Packaged: $OUT_FILE ($(du -h "$OUT_FILE" | awk '{print $1}'))"
