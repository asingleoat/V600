#!/usr/bin/env bash
# Runs scripts/check.sh on another machine with Nix (the Linux build, from a
# Mac): copies the files git sees, tracked and new but not ignored, to a
# scratch folder there, and runs the check in that machine's dev shell.
# Scans, exports, and other ignored files stay behind: rsync with a list of
# git's files, never the folder.
#
#   scripts/remote-check.sh HOST [check.sh options]
#   CEREALGRAIN_REMOTE_DIR=/tmp/x scripts/remote-check.sh HOST --quick
#
# HOST is anything ssh takes. The remote login shell may be any shell: the
# commands go through bash. To run real-scan tests there, link the scans into
# the remote folder's scans/ yourself; the copy has none.
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "usage: scripts/remote-check.sh HOST [check.sh options]" >&2
  exit 2
fi
host=$1
shift
remote_dir=${CEREALGRAIN_REMOTE_DIR:-/tmp/cerealgrain-check}
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

cd "$repo"
echo "remote-check: copying git's files to $host:$remote_dir" >&2
ssh "$host" "mkdir -p '$remote_dir'"
git ls-files -co --exclude-standard -z | rsync -a --from0 --files-from=- ./ "$host:$remote_dir/"

# (printf repeats its format at least once: nothing to quote, no format.)
quoted=
if [ $# -gt 0 ]; then quoted=$(printf ' %q' "$@"); fi
# The copy is made a git repository with every file staged, so that
# scripts/devenv.sh reads it as git+file: the synced .gitignore then keeps
# build output out of the Nix store.
ssh "$host" bash -s <<SCRIPT
set -euo pipefail
cd '$remote_dir'
[ -d .git ] || git init -q
git add -A
scripts/check.sh$quoted
SCRIPT
