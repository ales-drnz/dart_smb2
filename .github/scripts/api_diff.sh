#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Compares the API of the package with the latest version on pub.dev
# (dart_apitool), and writes the report to the step summary. Fails when the
# API breaks and the CHANGELOG entry of this version has no **Breaking**
# part. A run of dart_apitool that gives no report only warns.
#
# A change counts as breaking when the report lists it under its heading of
# breaking changes ("### 🚨 BREAKING CHANGES") and it is not a private super
# type of a class (a mixin named with "_"), which no user can name: a
# restructuring of private mixins is not a break. Nor is a change of a class
# that lib/dart_smb2.dart does not export, itself or through a file it
# exports: dart_apitool finds the pool's
# workers and buffers through its @internal members.
# API_DIFF_REPORT names a report to read instead of running dart_apitool
# (test/ci/api_diff_test.sh).
#
#   .github/scripts/api_diff.sh
set -euo pipefail
version="$(sed -n 's/^version: //p' pubspec.yaml)"
status=0
if [[ -n "${API_DIFF_REPORT:-}" ]]; then
  report="$API_DIFF_REPORT"
else
  report="$(mktemp)"
  dart pub global activate dart_apitool 0.23.2 >/dev/null
  dart pub global run dart_apitool:main diff \
    --old pub://dart_smb2 \
    --new . \
    --version-check-mode=none \
    --report-format=markdown \
    --report-file-path="$report" || status=$?
fi

if [[ ! -s "$report" ]]; then
  echo "::warning title=API against pub.dev::dart_apitool gave no report (exit $status)"
  exit 0
fi
{
  echo "## API of $version against pub.dev"
  cat "$report"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
cat "$report"

# The CHANGELOG entry of this version: from its heading to the next one.
entry="$(awk -v v="## [$version]" '
  index($0, v) == 1 { on = 1; next }
  on && /^## \[/ { exit }
  on { print }
' CHANGELOG.md)"

# The classes declared in files that lib/dart_smb2.dart does not export, nor
# are part of one it does. A class that is gone is in none of them.
internal=" "
if [[ -d lib/src ]]; then
  # The files that $1 names in a directive $2, from the package's root.
  named() {
    local uri
    sed -n "s/^$2 '\([^':]*\)'.*/\1/p" "$1" | while IFS= read -r uri; do
      realpath -m --relative-to=. "$(dirname "$1")/$uri"
    done
  }
  exported="lib/dart_smb2.dart"
  todo="$exported"
  while [[ -n "$todo" ]]; do
    found="$(for file in $todo; do named "$file" export; done | sort -u)"
    todo="$(grep -vxF "$exported" <<<"$found" || true)"
    exported+=$'\n'"$todo"
  done
  while IFS= read -r file; do
    whole="$(named "$file" 'part of')"
    grep -qxF "${whole:-$file}" <<<"$exported" && continue
    internal+="$(sed -nE 's/^(([a-z]+ )*)class ([A-Za-z0-9_]+).*/\3/p' "$file" | tr '\n' ' ')"
  done < <(find lib/src -name '*.dart' | sort)
fi

# The changes under the heading of breaking changes (whatever its emoji, not
# the heading of non-breaking ones), but a private super type and those of
# the classes above.
breaking="$(awk -v internal="$internal" '
  /^#+ / { on = (tolower($0) ~ /breaking/ && tolower($0) !~ /non-breaking/); own = 0; next }
  /^     \* / { own = $2 == "Class" && index(internal, " " $3 " ") }
  own { next }
  on && /\*\*/ && $0 !~ /Super Type "_[^"]*" (removed|added)/ { print }
' "$report")"
if [[ -n "$breaking" ]]; then
  echo "Breaking changes:"
  echo "$breaking"
  if grep -q '^\*\*Breaking\*\*' <<<"$entry"; then
    echo "API against pub.dev: breaking changes, stated in the CHANGELOG entry of $version"
  else
    echo "::error title=API against pub.dev::the API breaks against pub.dev and the CHANGELOG entry of $version has no **Breaking** part"
    exit 1
  fi
else
  echo "API against pub.dev: no breaking change"
fi
