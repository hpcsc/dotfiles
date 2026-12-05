#!/bin/bash

# Dependencies: mise (common-mise.sh), stow (common-stow.sh)
# This script requires ~/.local/bin/mise to execute yazi
# Note: must be after stow, because stow links ~/.config/yazi/package.toml, the list of packages that ya installs

# Source utility functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
set -e

echo_yellow "=== Installing the yazi packages in package.toml"
# without --discard, ya stops when an installed package differs from the hash in package.toml
~/.local/bin/mise exec yazi -- ya pkg install --discard
