#!/bin/bash

# Dependencies: stow binary (installed by OS package manager)
# This script creates symlinks for dotfiles including config files
# Platform-specific: macOS uses brew, Ubuntu uses apt, Fedora uses dnf

# Source utility functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
source "$SCRIPT_DIR/_stow-packages.sh"

function backup() {
  local backup_folder_name=~/dotfiles_backup
  mkdir -p $backup_folder_name

  for i in "${common_packages[@]}"; do
    echo_yellow "=== Backing up folder $i"
    # --filter tells rsync to do a directory merge with .gitignore files and have them exclude per git's rules
    rsync -v \
          --times \
          --remove-source-files \
          --delete \
          --recursive \
          --human-readable \
          --filter=':- .gitignore' \
          --files-from=<(ls -A "./link/common/$i") \
          $HOME \
          "${backup_folder_name}/${i}"
    echo_yellow "=== Folder $i is backed up to ${backup_folder_name}/${i}"
  done
}

# use --adopt option with stow so that stow import existing file from target (if have) to this dotfiles repo and then remove existing file from target
# git restore to revert the import
# this is a hack for stow to overwrite file in target if exist
function stow_packages() {
  local dir package target
  local stow_command

  # When ~/.claude does not exist, stow links the whole folder into the repo, and Claude Code then writes its sessions, history and caches into the repo
  mkdir -p ~/.claude

  while IFS=$'\t' read -r -u 3 dir package target; do
    echo_yellow "=== Stowing $dir/$package to $target"
    mkdir -p "$target"
    stow_command=(stow)
    [ -w "$target" ] || stow_command=(sudo stow)
    "${stow_command[@]}" -vv --dir="$dir" --target="$target" --adopt "$package" || echo_red "Failed to stow $package"
    git restore "$dir/$package"
  done 3< <(list_stow_packages common)
}

# backup
stow_packages

exit 0
