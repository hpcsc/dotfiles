#!/bin/bash

# Dependencies: macos-brew-bundle.sh (installs stow)
# This script stows macOS application settings
# Note: stow is installed by Homebrew in Brewfile

# Source utility functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
source "$SCRIPT_DIR/_stow-packages.sh"
set -e

is_macos || exit 0

function stow_packages() {
  local dir package target

  while IFS=$'\t' read -r -u 3 dir package target; do
    stow -vv \
         --dir="$dir" \
         --target="$target" \
         --stow "$package" || echo_red "Failed to stow $package"
  done 3< <(list_stow_packages macos)
}

stow_packages

exit 0
