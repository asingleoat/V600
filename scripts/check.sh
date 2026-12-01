#!/usr/bin/env bash
# The full local check, in the dev shell's environment (scripts/devenv.sh):
# the unit tests, the CLI and native UI builds, every headless UI smoke, and
# the checks that hardware smokes stay off. Hardware steps themselves never
# run here: they need a connected scanner and CEREALGRAIN_HARDWARE_SMOKE=1.
#
#   scripts/check.sh                    # everything
#   scripts/check.sh --quick            # unit tests and builds, no smokes
#   scripts/check.sh -Doptimize=ReleaseFast   # extra options for every zig build
#
# Each step's output goes to .zig-cache/check/<step>.log; a summary follows.
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo"
if [ -z "${CEREALGRAIN_DEVENV:-}" ]; then
  CEREALGRAIN_DEVENV=1 exec scripts/devenv.sh "$0" "$@"
fi

quick=0
options=()
for arg in "$@"; do
  case $arg in
    --quick) quick=1 ;;
    '') ;;
    *) options+=("$arg") ;;
  esac
done

# The UI smokes draw offscreen; without these they open real windows.
export SDL_VIDEODRIVER=dummy SDL_RENDER_DRIVER=software

logs=$repo/.zig-cache/check
mkdir -p "$logs"
passed=()
failed=()

step() {
  local name=$1
  shift
  local log=$logs/$name.log
  local started=$SECONDS
  printf '%-48s ' "$name"
  if zig build "$@" ${options[@]+"${options[@]}"} > "$log" 2>&1; then
    printf 'ok (%ds)\n' $((SECONDS - started))
    passed+=("$name")
  else
    printf 'FAILED (%ds), see %s\n' $((SECONDS - started)) "${log#"$repo"/}"
    failed+=("$name")
  fi
}

step test test --summary all
step build-cli
step build-ui -Dui=true
step scanner-smoke-skips scanner-smoke-skip scanner-processing-smoke-skip macos-scanner-smoke-skip

if [ "$quick" -eq 0 ]; then
  # Every native UI smoke the build defines, one at a time: some share
  # scratch folders.
  smokes=$(zig build -Dui=true -l ${options[@]+"${options[@]}"} | awk '{ print $1 }' | grep -E '^(ui-smoke|native-.*-smoke(-skip)?)$')
  for smoke in $smokes; do
    step "$smoke" -Dui=true "$smoke"
  done
fi

echo
echo "check: ${#passed[@]} passed, ${#failed[@]} failed"
if [ ${#failed[@]} -ne 0 ]; then
  printf '  failed: %s\n' "${failed[@]}"
  exit 1
fi
