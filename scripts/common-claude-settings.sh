#!/bin/bash

# Dependencies: mise-global (common-mise-global.sh) for jq
# This script merges common-claude-settings.json into ~/.claude/settings.json.
# Note: settings.json is not stowed, because Claude Code writes to it.

# Source utility functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
set -e

SETTINGS_FILE="$HOME/.claude/settings.json"
SHARED_FILE="$SCRIPT_DIR/common-claude-settings.json"

if [ ! -f "$SETTINGS_FILE" ]; then
  mkdir -p "$(dirname "$SETTINGS_FILE")"
  echo '{}' > "$SETTINGS_FILE"
fi

MERGED="$(jq -s --arg home "$HOME" -f "$SCRIPT_DIR/common-claude-settings.jq" "$SETTINGS_FILE" "$SHARED_FILE")"

printf '%s\n' "$MERGED" > "$SETTINGS_FILE"
echo_green "=== Merged $SHARED_FILE into $SETTINGS_FILE"
