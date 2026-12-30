#!/usr/bin/env bash
# Fixture tests for the doctor. Each case copies a repo and a home folder that the stow
# scripts of that repo linked, changes one of them, and asserts on what the doctor prints.
# Run with: tests/doctor-test.sh

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAIL=0

ok()    { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()   { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"; }
eq()    { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has()   { if grep -qE -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "a line matching $3" "$2"; fi; }
lacks() { if grep -qE -- "$3" <<<"$2"; then bad "$1" "no line matching $3" "$2"; else ok "$1"; fi; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

BASE="$WORK/base"
mkdir -p "$BASE/repo" "$BASE/home"

(
  cd "$REPO" &&
    git ls-files -z --cached --others --exclude-standard -- link scripts tools .gitignore |
    while IFS= read -r -d '' file; do
      { [ -e "$file" ] || [ -L "$file" ]; } && printf '%s\0' "$file"
    done |
    tar --null -T - -cf -
) | tar -xf - -C "$BASE/repo"

# /usr/local/bin is outside the home folder, and on a working machine its links point at the real repo.
sed -i.orig 's#usr-local-bin /usr/local/bin#usr-local-bin "$HOME/usr-local-bin"#' "$BASE/repo/scripts/_stow-packages.sh"
rm "$BASE/repo/scripts/_stow-packages.sh.orig"

git -C "$BASE/repo" init -q
git -C "$BASE/repo" add -A
git -C "$BASE/repo" commit -qm fixture

(
  cd "$BASE/repo" &&
    HOME="$BASE/home" bash scripts/common-stow.sh &&
    HOME="$BASE/home" bash scripts/macos-stow.sh &&
    HOME="$BASE/home" bash scripts/ubuntu-stow.sh
) >/dev/null 2>&1

# Starts a case: a fresh copy of the repo and the home folder that its stow scripts linked.
new_case() {
  rm -rf "$WORK/case"
  cp -R "$BASE" "$WORK/case"
  CASE_REPO="$WORK/case/repo"
  CASE_HOME="$WORK/case/home"
}

empty_home() {
  rm -rf "$CASE_HOME"
  mkdir -p "$CASE_HOME"
}

# Prints the output of the doctor, then a last line with its exit status.
doctor() {
  HOME="$CASE_HOME" "$CASE_REPO/scripts/_doctor.sh" "$@" 2>&1
  echo "exit=$?"
}

printf '\ndoctor: fixture\n'

eq "the fixture links /usr/local/bin into the home folder" \
  '1' "$(grep -c 'usr-local-bin "$HOME/usr-local-bin"' "$BASE/repo/scripts/_stow-packages.sh")"

printf '\ndoctor links\n'

new_case
out=$(doctor links)
eq "a home folder that the stow scripts linked passes" $'✓ links\nexit=0' "$out"

new_case
empty_home
out=$(doctor links)
has "an empty home folder fails" "$out" '^exit=1$'
has "an empty home folder misses the link of each file" "$out" 'missing link ~/\.bashrc$'
has "an empty home folder misses each target folder" "$out" 'missing folder ~/\.config/nvim$'
has "the fix for a missing link is the stow task" "$out" 'fix: task common:stow$'

new_case
touch "$CASE_REPO/link/common/dot-local/bin/new-tool"
out=$(doctor links)
has "a new file in a package is a missing link" "$out" 'missing link ~/\.local/bin/new-tool$'
has "a missing link fails the check" "$out" '^exit=1$'

new_case
rm "$CASE_REPO/link/common/dot-local/bin/git-rebase-merge"
out=$(doctor links)
has "a file deleted from the repo leaves a broken link" "$out" 'broken link ~/\.local/bin/git-rebase-merge$'
has "the fix for a broken link deletes the link" "$out" 'fix: rm .*/home/\.local/bin/git-rebase-merge$'

new_case
rm "$CASE_HOME/.bashrc"
echo 'local' >"$CASE_HOME/.bashrc"
out=$(doctor links)
has "a file in place of a link is a conflict" "$out" 'conflict in ~: .*\.bashrc'
has "the fix for a conflict says that stow replaces the file" "$out" 'fix: task common:stow \(it replaces each conflicting file'

new_case
mkdir -p "$CASE_REPO/link/common/new-package"
touch "$CASE_REPO/link/common/new-package/.newrc"
out=$(doctor links)
has "a file outside every stow package is reported" "$out" 'not in a stow package: link/common/new-package/\.newrc$'
has "the fix for a file outside every stow package names the list" "$out" 'fix: add the package to scripts/_stow-packages\.sh$'

new_case
rm -rf "$CASE_REPO/link/common/archon"
out=$(doctor links)
has "a package in the list that the repo does not have is reported" "$out" 'stow cannot check link/common/archon: '
has "a package that stow cannot check fails the check" "$out" '^exit=1$'

new_case
out=$(doctor links)
lacks "the lib and share folders that clerk reaches through bin are not reported" "$out" 'dot-local/(lib|share)'

printf '\ndoctor claude-settings\n'

new_case
out=$(doctor claude-settings)
has "a missing settings file is reported" "$out" 'missing ~/\.claude/settings\.json$'

new_case
HOME="$CASE_HOME" bash "$CASE_REPO/scripts/common-claude-settings.sh" >/dev/null
out=$(doctor claude-settings)
eq "settings that the merge script wrote pass" $'✓ claude-settings\nexit=0' "$out"

new_case
HOME="$CASE_HOME" bash "$CASE_REPO/scripts/common-claude-settings.sh" >/dev/null
jq '.permissions.allow += ["Bash(zzz-local-only:*)", "Bash(aaa-local-only:*)"]' "$CASE_HOME/.claude/settings.json" >"$WORK/settings.json"
mv "$WORK/settings.json" "$CASE_HOME/.claude/settings.json"
out=$(doctor claude-settings)
eq "permissions that only this machine has, in any order, pass" $'✓ claude-settings\nexit=0' "$out"

new_case
HOME="$CASE_HOME" bash "$CASE_REPO/scripts/common-claude-settings.sh" >/dev/null
jq '.permissions.allow += ["Bash(new-shared:*)"]' "$CASE_REPO/scripts/common-claude-settings.json" >"$WORK/shared.json"
mv "$WORK/shared.json" "$CASE_REPO/scripts/common-claude-settings.json"
out=$(doctor claude-settings)
has "a shared permission that is not merged is reported" "$out" '^[[:space:]]+\+ +"Bash\(new-shared:\*\)",?$'
has "the fix for settings that are not merged is the merge task" "$out" 'fix: task common:claude-settings$'

printf '\ndoctor builds\n'

new_case
out=$(doctor builds)
has "a tool that was never built is reported" "$out" 'missing ~/\.local/bin/clerk-ui$'
has "the fix for a missing tool builds it" "$out" 'fix: \(cd tools/clerk-ui && .* go build -o ~/\.local/bin/clerk-ui \.\)$'

build_all_tools() {
  local tool_dir
  for tool_dir in "$CASE_REPO"/tools/*/; do
    touch "$CASE_HOME/.local/bin/$(basename "$tool_dir")"
    chmod +x "$CASE_HOME/.local/bin/$(basename "$tool_dir")"
  done
}

new_case
find "$CASE_REPO/tools" -type f -exec touch -t 201901010000 {} +
build_all_tools
out=$(doctor builds)
eq "tools built after their last change pass" $'✓ builds\nexit=0' "$out"

new_case
find "$CASE_REPO/tools" -type f -exec touch -t 201901010000 {} +
build_all_tools
touch "$CASE_REPO/tools/workmux-new-form/main.go"
touch -t 202001010000 "$CASE_HOME/.local/bin/workmux-new-form"
out=$(doctor builds)
has "a tool older than its source is reported" "$out" 'workmux-new-form is older than tools/workmux-new-form/main\.go$'

new_case
find "$CASE_REPO/tools" -type f -exec touch -t 201901010000 {} +
build_all_tools
touch -t 202001010000 "$CASE_HOME/.local/bin/clerk-ui"
touch "$CASE_REPO/tools/clerk-ui/ui_test.go"
out=$(doctor builds)
eq "a change to a test file does not make the tool old" $'✓ builds\nexit=0' "$out"

printf '\ndoctor plugins\n'

plugin_config() {
  cat >"$CASE_REPO/link/common/tmux/.tmux.conf" <<'EOF'
set -g @plugin 'owner/listed'
# set -g @plugin 'owner/commented'
EOF
  cat >"$CASE_REPO/link/common/dot-config/.config/yazi/package.toml" <<'EOF'
[[plugin.deps]]
use = "owner/plugins:some-plugin"
rev = "1"
hash = "1"

[[flavor.deps]]
use = "owner/some-flavor"
rev = "1"
hash = "1"
EOF
}

new_case
plugin_config
out=$(doctor plugins)
has "a missing tmux plugin manager is reported" "$out" 'missing tmux plugin tmux-plugins/tpm$'
has "a missing tmux plugin is reported" "$out" 'missing tmux plugin owner/listed$'
lacks "a tmux plugin in a comment is not reported" "$out" 'owner/commented'
has "a missing yazi plugin is reported" "$out" 'missing yazi plugin owner/plugins:some-plugin$'
has "a missing yazi flavor is reported" "$out" 'missing yazi flavor owner/some-flavor$'

new_case
plugin_config
mkdir -p "$CASE_HOME/.tmux/plugins/tpm" "$CASE_HOME/.tmux/plugins/listed"
mkdir -p "$CASE_HOME/.config/yazi/plugins/some-plugin.yazi" "$CASE_HOME/.config/yazi/flavors/some-flavor.yazi"
out=$(doctor plugins)
eq "installed plugins pass" $'✓ plugins\nexit=0' "$out"

printf '\ndoctor files\n'

# Runs the gitconfig script, with $1 as WORK_MACHINE.
create_gitconfigs() {
  HOME="$CASE_HOME" WORK_MACHINE="$1" bash "$CASE_REPO/scripts/common-gitconfig.sh"
}

new_case
out=$(doctor files)
has "a missing personal git config is reported" "$out" 'missing ~/\.gitconfig-personal$'
has "the fix for a missing git config is the gitconfig task" "$out" 'fix: task common:gitconfig$'

new_case
create_gitconfigs 1 >/dev/null
out=$(doctor files)
has "the placeholder email that the gitconfig script writes is reported" "$out" 'gitconfig-work has the placeholder email'

new_case
create_gitconfigs 1 >/dev/null
git config -f "$CASE_HOME/.gitconfig-work" user.email someone@example.com
mkdir -p "$CASE_HOME/.config/fnox" "$CASE_HOME/.zprezto"
touch "$CASE_HOME/.config/fnox/config.toml" "$CASE_HOME/.config/mise/config.local.toml"
out=$(doctor files)
eq "a home folder with each file passes" $'✓ files\nexit=0' "$out"

create_gitconfigs 1 >/dev/null
eq "the gitconfig script keeps a work git config that exists" \
  'someone@example.com' "$(git config -f "$CASE_HOME/.gitconfig-work" user.email)"

rm "$CASE_HOME/.gitconfig-work"
create_gitconfigs '' >/dev/null
eq "the gitconfig script creates no work git config when WORK_MACHINE is empty" \
  '.gitconfig-personal' "$(cd "$CASE_HOME" && ls -d .gitconfig-*)"
out=$(doctor files)
eq "a personal machine, which has no work git config, passes" $'✓ files\nexit=0' "$out"

printf '\ndoctor usage\n'

new_case
out=$(doctor no-such-check)
has "an unknown check is an error" "$out" '^unknown check: no-such-check$'
has "an unknown check exits with 2" "$out" '^exit=2$'

out=$(doctor --help)
has "--help lists the checks" "$out" '^checks: links claude-settings mise brew builds plugins files$'
has "--help exits with 0" "$out" '^exit=0$'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
