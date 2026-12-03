#!/usr/bin/env bash
# ci/workspace-drive.sh — print the lowercased drive letter of the runner's
# workspace (tebako-runtime-ruby#405). GITHUB_WORKSPACE / RUNNER_WORKSPACE
# are the runner's own native spelling of the workspace (D:\a\... on a D:
# draw); pwd -W is the msys2/git-bash view of the actual cwd. The letter is
# lowercased: cmake records its CMakeCache dir with a downcased drive
# (c:/a/...) while other producers keep the env spelling (C:/a/...) — the
# two spell one drive. NEVER a hardcoded letter: the hosted windows fleet is
# mid-rollout with mixed C:\a / D:\a workspace configs, and whichever side
# of that split this script assumes, the other draw is silently wrong.
set -euo pipefail

ws="${GITHUB_WORKSPACE:-${RUNNER_WORKSPACE:-}}"
if [ -z "$ws" ]; then
  # git-bash and msys2 both implement pwd -W (the Windows form of the cwd).
  ws=$(pwd -W 2>/dev/null || pwd)
fi

drive=$(printf '%s' "${ws:0:1}" | tr '[:upper:]' '[:lower:]')
case "$drive" in
  [a-z]) printf '%s\n' "$drive" ;;
  *) echo "::error::workspace path '${ws}' names no windows drive letter (not a windows runner?)" >&2; exit 1 ;;
esac
