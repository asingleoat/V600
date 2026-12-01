#!/usr/bin/env bash
# Runs a command in the flake's dev shell environment without an interactive
# `nix develop`: for scripts, editors, agents, and a remote copy of the tree.
#
#   scripts/devenv.sh zig build test --summary all
#   scripts/devenv.sh --shell webgpu zig build -Dwebgpu=true webgpu-smoke
#
# The environment is captured once with `nix print-dev-env` into
# .zig-cache/devenv/ and reused until flake.nix or flake.lock changes, or
# Nix garbage-collects a store path it names; then it is captured again.
# The command runs in the current directory.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
shell=default
if [ "${1:-}" = "--shell" ]; then
  shell=${2:?"--shell needs a dev shell name"}
  shift 2
fi
if [ $# -eq 0 ]; then
  echo "usage: scripts/devenv.sh [--shell NAME] COMMAND [ARGS...]" >&2
  exit 2
fi

# A git checkout is read as git+file, which takes only the files git
# tracks. A plain path would copy the whole folder into the Nix store, scans
# and exports included, so a copy without .git (a synced tree on another
# machine) must be small.
if git -C "$repo" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
  flake="git+file://$repo"
else
  size_kb=$(du -sk "$repo" | cut -f1)
  if [ "$size_kb" -gt 512000 ]; then
    echo "devenv: $repo is not a git checkout and holds $((size_kb / 1024)) MB;" >&2
    echo "devenv: nix would copy all of it into the store. Sync only git's files (scripts/remote-check.sh does)." >&2
    exit 1
  fi
  flake="path:$repo"
fi

cache=$repo/.zig-cache/devenv
key=$(cat "$repo/flake.nix" "$repo/flake.lock" | cksum | cut -d' ' -f1)
system=$(uname -sm | tr ' ' '-')
env_file=$cache/$shell-$system-$key.sh

current() {
  [ -s "$env_file" ] || return 1
  local path
  while read -r path; do
    [ -e "$path" ] || return 1
  # (All-e hashes are placeholders for outputs a shell never builds.)
  done < <(grep -o '/nix/store/[a-z0-9]\{32\}-[A-Za-z0-9+._-]*' "$env_file" | grep -v '/nix/store/e\{32\}-' | sort -u)
}

if ! current; then
  mkdir -p "$cache"
  echo "devenv: capturing the $shell dev shell (nix print-dev-env $flake#$shell)..." >&2
  nix print-dev-env "$flake#$shell" > "$env_file.partial"
  rm -f "$cache/$shell-$system"-*.sh
  mv "$env_file.partial" "$env_file"
fi

here=$PWD
# The captured script also runs the shell hook, which may print; keep the
# command's own output clean.
# It is written for an interactive shell, not for `set -eu`.
set +eu +o pipefail
# shellcheck disable=SC1090
source "$env_file" > /dev/null 2>&1
cd "$here"
exec "$@"
