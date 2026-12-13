#!/bin/bash

# Dependencies: ubuntu-install-common-tools.sh (installs stow)
# This script stows Ubuntu application settings
# Note: stow is installed by ubuntu-install-common-tools.sh

# Source utility functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
source "$SCRIPT_DIR/_stow-packages.sh"
set -e

is_ubuntu || exit 0

function stow_packages() {
  local dir package target

  while IFS=$'\t' read -r -u 3 dir package target; do
    mkdir -p "$target"
    stow -vv \
      --dir="$dir" \
      --target="$target" \
      --stow "$package" || echo_red "Failed to stow $package"
  done 3< <(list_stow_packages ubuntu)
}

stow_packages
