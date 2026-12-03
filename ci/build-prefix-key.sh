#!/usr/bin/env bash
# ci/build-prefix-key.sh — emit the .build prefix cache key's workspace-drive
# segment (tebako-runtime-ruby#405) into GITHUB_OUTPUT as `suffix`.
#
# The restored .build prefix bakes ABSOLUTE paths at configure/prepare time:
# CMakeCache.txt's CMAKE_CACHEFILE_DIR (cmake refuses a configure under a
# different spelling: "different than the directory c:/a/... where
# CMakeCache.txt was created"), the ruby Makefile's TEBAKO_MINILIBS with
# TEBAKO_RUST_LIBDIR spelled absolute, config.status's LIBRUBYARG_STATIC.
# Restored under a runner whose workspace sits on a DIFFERENT drive, the
# tree is dead by construction — configure refuses it and the miniruby link
# dies on the stale drive's link-unit archives (run 46526021929 attempts
# 1-2: a main-leg C:\a cache restored on a D:\a PR runner). The key segment
# makes a cross-drive restore impossible BY CONSTRUCTION: a D:\a leg only
# ever restores a D:\a-baked prefix. POSIX hosts have no drive letter —
# the segment is empty there and the key is byte-identical to before.
set -euo pipefail

suffix=""
if [ "${LEG_OS:?LEG_OS unset}" = "windows" ]; then
  drive=$(bash ci/workspace-drive.sh)
  suffix="-wsdrive-${drive}"
fi
echo "suffix=${suffix}" >> "$GITHUB_OUTPUT"
echo "build prefix key workspace-drive segment: '${suffix}'"
