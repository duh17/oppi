#!/usr/bin/env bash
# Install every tracked hook in .githooks/ into this repository's hooks folder,
# <git common dir>/hooks, which every worktree of the repository shares. Run it from the checkout
# whose hooks should be installed; running it again changes nothing.
#
#   scripts/install-git-hooks.sh
#
# The installed pre-commit and pre-push hand each run to the checkout's own copy, so a later edit
# to them needs no reinstall; commit-msg runs as installed. A hooks folder git does not read
# (core.hooksPath set elsewhere) gets a warning.
set -euo pipefail
repo_root="$(git rev-parse --show-toplevel)"
hooks_dir="$(git rev-parse --path-format=absolute --git-common-dir)/hooks"
mkdir -p "$hooks_dir"
for source in "$repo_root"/.githooks/*; do
  [[ -f "$source" ]] || continue
  name="${source##*/}"
  target="$hooks_dir/$name"
  if [[ -x "$target" ]] && cmp -s "$source" "$target"; then
    echo "unchanged: $target"
  else
    install -m 755 "$source" "$target"
    echo "installed: $target"
  fi
done
read_by_git="$(git rev-parse --path-format=absolute --git-path hooks)"
if [[ "$read_by_git" != "$hooks_dir" ]]; then
  echo "warning: git reads hooks from $read_by_git (core.hooksPath), not $hooks_dir" >&2
fi
