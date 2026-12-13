#!/bin/bash

# Usage: _doctor.sh [check...]
# Compares this machine with the repo and prints each difference with the command that fixes it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_utilities.sh"
source "$SCRIPT_DIR/_stow-packages.sh"
cd "$SCRIPT_DIR/.." || exit 1

all_checks="links claude-settings mise brew builds plugins files"

outside_stow_packages=(
  # clerk finds lib and share through the resolved path of ~/.local/bin/clerk
  link/common/dot-local/lib/
  link/common/dot-local/share/
  # others/macos/vscode/setup.sh stows it, together with the extensions
  link/macos/Applications/vscode/
)

[ -t 1 ] && use_colour=1

paint() {
  if [ -n "$use_colour" ]; then
    printf '%b%s%b' "$1" "$2" "$NC"
  else
    printf '%s' "$2"
  fi
}

tilde() {
  local home_prefix="$HOME/"
  case "$1" in
    "$HOME") printf '~' ;;
    "$HOME"/*) printf '~/%s' "${1#$home_prefix}" ;;
    *) printf '%s' "$1" ;;
  esac
}

indent() {
  sed 's/^/  /'
}

platform_groups() {
  echo common
  if is_macos; then
    echo macos
  elif is_ubuntu; then
    echo ubuntu
  fi
}

stow_task() {
  case "$1" in
    common) echo common:stow ;;
    macos) echo macos:stow-macos ;;
    ubuntu) echo ubuntu:stow ;;
  esac
}

check_links() {
  local group
  for group in $(platform_groups); do
    check_links_of_group "$group"
  done
  check_files_outside_stow_packages
}

check_links_of_group() {
  local group=$1
  local dir package target output status line
  local missing="" conflicts="" broken="" broken_paths=""

  while IFS=$'\t' read -r -u 3 dir package target; do
    if [ ! -d "$target" ]; then
      missing+="missing folder $(tilde "$target")"$'\n'
      continue
    fi

    output=$(stow -n -v --dir="$dir" --target="$target" "$package" 2>&1)
    status=$?
    while IFS= read -r line; do
      missing+="missing link $(tilde "$target/$line")"$'\n'
    done < <(sed -n '/(reverts previous action)$/d; s/^LINK: \(.*\) => .*$/\1/p' <<<"$output")
    while IFS= read -r line; do
      conflicts+="conflict in $(tilde "$target"): $line"$'\n'
    done < <(sed -n 's/^  \* //p' <<<"$output")
    if [ "$status" -ne 0 ] && ! grep -q '^  \* ' <<<"$output"; then
      conflicts+="stow cannot check $dir/$package: $(head -1 <<<"$output")"$'\n'
    fi

    while IFS= read -r line; do
      [ -e "$target/$line" ] && continue
      broken+="broken link $(tilde "$target/$line")"$'\n'
      broken_paths+=" $(printf '%q' "$target/$line")"
    done < <(stow -n -v -D --dir="$dir" --target="$target" "$package" 2>&1 | sed -n '/(reverts previous action)$/d; s/^UNLINK: //p')
  done 3< <(list_stow_packages "$group")

  printf '%s%s' "$missing" "$conflicts"
  if [ -n "$conflicts" ] && [ "$group" = common ]; then
    echo "fix: task $(stow_task "$group") (it replaces each conflicting file with the file in the repo)"
  elif [ -n "$conflicts" ]; then
    echo "fix: move each conflicting file away, then run task $(stow_task "$group")"
  elif [ -n "$missing" ]; then
    echo "fix: task $(stow_task "$group")"
  fi

  if [ -n "$broken" ]; then
    printf '%s' "$broken"
    echo "fix: rm$broken_paths"
  fi
}

check_files_outside_stow_packages() {
  local prefixes file found=""

  prefixes=$(
    for group in common macos ubuntu; do
      list_stow_packages "$group" | awk -F'\t' '{ print $1 "/" $2 "/" }'
    done
    printf '%s\n' "${outside_stow_packages[@]}"
  )

  while IFS= read -r file; do
    [ -e "$file" ] && found+="not in a stow package: $file"$'\n'
  done < <(
    git -c core.quotePath=false ls-files --cached --others --exclude-standard link |
      awk 'NR == FNR { prefixes[NR] = $0; count = NR; next }
           { for (i = 1; i <= count; i++) if (index($0, prefixes[i]) == 1) next; print }' <(printf '%s\n' "$prefixes") -
  )

  if [ -n "$found" ]; then
    printf '%s' "$found"
    echo "fix: add the package to scripts/_stow-packages.sh"
  fi
}

check_claude_settings() {
  local settings="$HOME/.claude/settings.json"
  local shared=scripts/common-claude-settings.json
  local sort_arrays='walk(if type == "array" then sort else . end)'
  local current merged changes

  if ! command -v jq >/dev/null; then
    echo "jq is not installed"
    echo "fix: task common:mise-global"
    return
  fi
  if [ ! -f "$settings" ]; then
    echo "missing $(tilde "$settings")"
    echo "fix: task common:claude-settings"
    return
  fi
  if ! current=$(jq -S "$sort_arrays" "$settings" 2>&1); then
    echo "$(tilde "$settings") is not valid JSON: $current"
    return
  fi

  merged=$(jq -s --arg home "$HOME" -f scripts/common-claude-settings.jq "$settings" "$shared" | jq -S "$sort_arrays")
  changes=$(diff <(printf '%s\n' "$current") <(printf '%s\n' "$merged") | sed -n 's/^< /- /p; s/^> /+ /p')
  if [ -n "$changes" ]; then
    echo "the merge of $shared changes $(tilde "$settings"):"
    printf '%s\n' "$changes" | indent
    echo "fix: task common:claude-settings"
  fi
}

check_mise() {
  local mise="$HOME/.local/bin/mise"
  local errors missing status

  if [ ! -x "$mise" ]; then
    echo "missing $(tilde "$mise")"
    echo "fix: task common:mise"
    return
  fi

  errors=$(mktemp)
  missing=$(MISE_EXPERIMENTAL=true "$mise" --cd "$HOME" ls --missing 2>"$errors")
  status=$?
  if [ "$status" -ne 0 ]; then
    echo "mise ls --missing failed:"
    indent <"$errors"
  elif [ -n "$missing" ]; then
    echo "mise does not have these tools installed:"
    printf '%s\n' "$missing" | indent
    echo "fix: task common:mise-global"
  fi
  rm -f "$errors"
}

check_brew() {
  local output

  is_macos || return 0
  if ! command -v brew >/dev/null; then
    echo "brew is not installed"
    echo "fix: see docs/setup/macos.md"
    return
  fi

  if ! output=$(HOMEBREW_NO_AUTO_UPDATE=1 brew bundle check --file=Brewfile --no-upgrade --verbose 2>&1); then
    grep '^→' <<<"$output" || printf '%s\n' "$output"
    echo "fix: task macos:brew-bundle"
  fi
}

check_builds() {
  local tool_dir tool binary newer

  for tool_dir in tools/*/; do
    tool_dir=${tool_dir%/}
    tool=$(basename "$tool_dir")
    binary="$HOME/.local/bin/$tool"
    if [ ! -x "$binary" ]; then
      echo "missing $(tilde "$binary")"
    else
      newer=$(find "$tool_dir" -type f ! -name '*_test.go' -newer "$binary" | head -1)
      [ -z "$newer" ] && continue
      echo "$(tilde "$binary") is older than $newer"
    fi
    echo "fix: (cd $tool_dir && ~/.local/bin/mise exec go -- go build -o ~/.local/bin/$tool .)"
  done
}

check_plugins() {
  check_tmux_plugins
  check_yazi_packages
}

check_tmux_plugins() {
  local plugin missing=""

  for plugin in tmux-plugins/tpm $(sed -nE "s/^[[:space:]]*set(-option)?[[:space:]]+-g[[:space:]]+@plugin[[:space:]]+['\"]([^'\"]+)['\"].*/\2/p" link/common/tmux/.tmux.conf); do
    [ -d "$HOME/.tmux/plugins/${plugin##*/}" ] || missing+="missing tmux plugin $plugin"$'\n'
  done

  if [ -n "$missing" ]; then
    printf '%s' "$missing"
    echo "fix: task common:tmux"
  fi
}

check_yazi_packages() {
  local package_file=link/common/dot-config/.config/yazi/package.toml
  local kind use name missing=""

  [ -f "$package_file" ] || return 0
  while read -r kind use; do
    name=${use##*[/:]}
    name=${name%.yazi}
    [ -d "$HOME/.config/yazi/${kind}s/$name.yazi" ] || missing+="missing yazi $kind $use"$'\n'
  done < <(awk -F'"' '/^\[\[plugin\.deps\]\]/ { kind = "plugin" }
                      /^\[\[flavor\.deps\]\]/ { kind = "flavor" }
                      /^use[[:space:]]*=/ { print kind, $2 }' "$package_file")

  if [ -n "$missing" ]; then
    printf '%s' "$missing"
    echo "fix: task common:configure-yazi"
  fi
}

check_files() {
  local path task

  while read -r path task; do
    [ -e "$HOME/$path" ] || printf 'missing ~/%s\nfix: task %s\n' "$path" "$task"
  done <<'EOF'
.gitconfig-personal common:gitconfig
.gitconfig-work common:gitconfig
.config/fnox/config.toml common:fnox
.config/mise/config.local.toml common:mise-global
.zprezto common:prezto
EOF

  if [ "$(git config -f "$HOME/.gitconfig-work" user.email 2>/dev/null)" = REPLACE_WITH_WORK_EMAIL ]; then
    echo "~/.gitconfig-work has the placeholder email REPLACE_WITH_WORK_EMAIL"
    echo "fix: git config -f ~/.gitconfig-work user.email <your work email>"
  fi
}

default_checks() {
  local name
  for name in $all_checks; do
    if [ "$name" = brew ] && ! is_macos; then
      continue
    fi
    echo "$name"
  done
}

usage() {
  cat <<EOF
usage: task doctor [-- <check>...]

Compares this machine with the repo. With no check named, it runs every check.

checks: $all_checks
EOF
}

run_check() {
  local name=$1 output

  output=$("check_${name//-/_}")
  if [ -z "$output" ]; then
    printf '%s %s\n' "$(paint "$GREEN" ✓)" "$name"
    return 0
  fi
  printf '%s %s\n' "$(paint "$RED" ✗)" "$name"
  printf '%s\n' "$output" | sed 's/^/    /'
  return 1
}

main() {
  local checks name failed=0

  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
  esac

  if [ $# -eq 0 ]; then
    checks=$(default_checks)
  else
    checks="$*"
  fi

  for name in $checks; do
    case " $all_checks " in
      *" $name "*) ;;
      *)
        echo "unknown check: $name" >&2
        usage >&2
        exit 2
        ;;
    esac
  done

  for name in $checks; do
    run_check "$name" || failed=1
  done
  exit "$failed"
}

main "$@"
