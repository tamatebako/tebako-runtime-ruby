#!/usr/bin/env bash
# ci/build-prefix-workspace-guard.sh — tebako-runtime-ruby#405's named
# assert, run on every windows host leg BEFORE the build: a restored
# .build prefix must bake THIS runner's workspace drive, and the link
# rules' absolute link-unit references must resolve on it.
#
# The prefix cache key carries the workspace-drive segment (the
# prefix-drive step), so a cross-drive restore cannot happen — a mismatch
# here names a key-wiring drift, never something a re-run fixes. The two
# checks are the exact failure surfaces of run 46526021929 (a main-leg
# C:\a prefix restored on a D:\a runner, attempts 1-2):
#   * cmake configure died: "The current CMakeCache.txt directory
#     D:/a/.../.build/o/CMakeCache.txt is different than the directory
#     c:/a/.../.build/o where CMakeCache.txt was created";
#   * the miniruby link died: "no such file or directory:
#     'C:/a/.../link-unit/libtebako_driver.a'" (TEBAKO_MINILIBS bakes
#     TEBAKO_RUST_LIBDIR absolute at prepare time; the restored tree's
#     stamps skip prepare, so the stale spelling survives).
set -euo pipefail

# The current workspace in the link rules' own spelling: forward slashes,
# lowercased (cmake downcases the drive in CMakeCache.txt; the env
# spelling keeps its case).
ws_raw="${GITHUB_WORKSPACE:-${RUNNER_WORKSPACE:-}}"
if [ -z "$ws_raw" ]; then
  ws_raw=$(pwd -W 2>/dev/null || pwd)
fi
ws=$(printf '%s' "${ws_raw//\\//}" | tr '[:upper:]' '[:lower:]')

fail=0

# Check 1: the restored CMakeCache's recorded configure dir must BE this
# runner's .build/o (case/spelling-normalized — this is the same
# comparison cmake's "different than the directory" error performs).
cachefile=.build/o/CMakeCache.txt
if [ -f "$cachefile" ]; then
  recorded=$(sed -n 's/^CMAKE_CACHEFILE_DIR:INTERNAL=//p' "$cachefile" | tr '[:upper:]' '[:lower:]')
  if [ -n "$recorded" ] && [ "$recorded" != "${ws}/.build/o" ]; then
    echo "::error::the restored .build prefix was configured under ${recorded}, but this runner's workspace spells it ${ws}/.build/o — a foreign-drive restore (tebako-runtime-ruby#405; run 46526021929). The prefix cache key must carry the workspace-drive segment (the prefix-drive step); a mismatch here is a key-wiring drift, never a re-run fix."
    fail=1
  fi
fi

# Check 2: every absolute link-unit archive reference baked into the
# restored ruby build tree (TEBAKO_MINILIBS in Makefile, LIBRUBYARG_STATIC
# in config.status) must resolve on this runner — the spelling the link
# rules will actually use. No such Makefile/config.status yet (a fresh or
# never-configured prefix) is fine: prepare/configure will bake this
# runner's own spelling.
for f in .build/deps/src/_ruby_*/Makefile .build/deps/src/_ruby_*/config.status; do
  [ -f "$f" ] || continue
  refs=$(grep -hoE '[A-Za-z]:/[^ ]*/link-unit/[^ ]*\.a' "$f" | sort -u || true)
  for ref in $refs; do
    if [ ! -s "$ref" ]; then
      echo "::error::$f bakes link-unit archive ${ref}, which does not exist on this runner — a foreign-drive restore (tebako-runtime-ruby#405; the miniruby link dies on exactly this spelling). The prefix cache key must carry the workspace-drive segment."
      fail=1
    fi
  done
done

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "build prefix workspace-drive guard OK (workspace ${ws})"
