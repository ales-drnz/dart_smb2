#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Applies the patch $1 to the Flutter on PATH, whose tool is then built again
# at its next run. Does nothing when Flutter already has the change: a cache
# saved with it, or a release that brings it, and then the patch can go.
# Fails when the patch no longer fits.
set -euo pipefail

patch="$(realpath "$1")"
flutter="$(cd "$(dirname "$(command -v flutter)")/.." && pwd)"
if git -C "$flutter" apply --reverse --check "$patch" 2> /dev/null; then
  echo "Flutter already has $(basename "$patch")."
  exit 0
fi
# A cache may hold an older version of the patch.
git -C "$flutter" checkout -q -- packages/flutter_tools
git -C "$flutter" apply "$patch"
rm -f "$flutter/bin/cache/flutter_tools.snapshot" "$flutter/bin/cache/flutter_tools.stamp"
echo "Applied $(basename "$patch") to $flutter."
