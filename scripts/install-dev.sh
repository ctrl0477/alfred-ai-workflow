#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
"$ROOT_DIR/scripts/build.sh"

ALFRED_WORKFLOWS_DIR="${ALFRED_WORKFLOWS_DIR:-$HOME/Library/Application Support/Alfred/Alfred.alfredpreferences/workflows}"

if [[ ! -d "$ALFRED_WORKFLOWS_DIR" ]]; then
    echo "Error: Alfred workflows directory not found at: $ALFRED_WORKFLOWS_DIR" >&2
    echo "Set ALFRED_WORKFLOWS_DIR if you sync Alfred preferences to a custom location." >&2
    exit 1
fi

LINK_PATH="$ALFRED_WORKFLOWS_DIR/user.workflow.alfred-pi"
TARGET_PATH="$ROOT_DIR/workflow"

if [[ -L "$LINK_PATH" ]]; then
    CURRENT_TARGET="$(readlink "$LINK_PATH")"
    if [[ "$CURRENT_TARGET" != "$TARGET_PATH" ]]; then
        rm "$LINK_PATH"
        ln -s "$TARGET_PATH" "$LINK_PATH"
        echo "==> Updated dev symlink: $LINK_PATH -> $TARGET_PATH"
    else
        echo "==> Dev symlink already linked: $LINK_PATH -> $TARGET_PATH"
    fi
elif [[ -e "$LINK_PATH" ]]; then
    echo "Error: Non-symlink already exists at $LINK_PATH; please remove or back it up manually." >&2
    exit 1
else
    ln -s "$TARGET_PATH" "$LINK_PATH"
    echo "==> Installed dev symlink: $LINK_PATH -> $TARGET_PATH"
fi

# Ask Alfred 6 to reload the workflow so info.plist edits take effect immediately
osascript -e 'tell application id "com.runningwithcrayons.Alfred" to reload workflow "com.ctrl0477.alfred-pi"' 2>/dev/null || true

echo "==> Trigger 'pi' in Alfred 6 to launch the workflow."
