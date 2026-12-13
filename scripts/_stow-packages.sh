#!/bin/bash

common_packages=(
  bash
  claude
  archon
  git
  vim
  zsh
  tmux
  shell
  task
)

macos_packages=(
  Rectangle
  PathFinder
)

print_stow_package() {
  printf '%s\t%s\t%s\n' "$1" "$2" "$3"
}

# Prints one line for each stow package of a group (common, macos or ubuntu): the stow folder, the package and the
# target, separated by tabs. The stow folders are relative to the root of the repo.
list_stow_packages() {
  local group=$1 package dot_config_dir

  case "$group" in
    common)
      for package in "${common_packages[@]}"; do
        print_stow_package link/common "$package" "$HOME"
      done
      print_stow_package link/common/dot-config starship "$HOME/.config"
      for dot_config_dir in link/common/dot-config/.config/*/; do
        package=$(basename "$dot_config_dir")
        print_stow_package link/common/dot-config/.config "$package" "$HOME/.config/$package"
      done
      print_stow_package link/common/dot-local bin "$HOME/.local/bin"
      print_stow_package link/common usr-local-bin /usr/local/bin
      ;;
    macos)
      for package in "${macos_packages[@]}"; do
        print_stow_package link/macos/Applications "$package" "$HOME"
      done
      ;;
    ubuntu)
      print_stow_package link/ubuntu copyq "$HOME/.config/copyq"
      print_stow_package link/ubuntu vscode "$HOME/.config/Code/User"
      ;;
    *)
      echo "list_stow_packages: unknown group $group" >&2
      return 1
      ;;
  esac
}
