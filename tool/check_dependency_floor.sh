#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be
# found in the LICENSE file.

# check_dependency_floor.sh: analyzes lib/ and hook/ against the oldest
# hooks, code_assets and meta the pubspec allows. Flutter-OH 3.41 pins meta
# 1.17.0, which holds hooks at 2.0.2 and code_assets at 1.2.1: an app on it
# resolves those, so the package and its build hook must compile with them.
# The dev dependencies need newer ones, so the check runs on a copy without
# them.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp -r "$root/lib" "$root/hook" "$root/pubspec.yaml" "$root/analysis_options.yaml" "$work/"
python3 -I - "$work/pubspec.yaml" <<'PY'
import re, sys
p = sys.argv[1]
t = re.sub(r'\ndev_dependencies:\n(?:  .*\n)*', '\n', open(p).read())
t += '\ndependency_overrides:\n  hooks: 2.0.2\n  code_assets: 1.2.1\n  meta: 1.17.0\n'
open(p, 'w').write(t)
PY
cd "$work"
dart pub get >/dev/null
dart analyze --fatal-infos lib hook
