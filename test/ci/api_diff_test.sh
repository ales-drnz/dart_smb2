#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Tests .github/scripts/api_diff.sh on reports written as dart_apitool 0.23.2
# writes them, without running it (API_DIFF_REPORT).
#
#   bash test/ci/api_diff_test.sh
set -euo pipefail
source "$(dirname "$0")/harness.sh"
script="$repo_root/.github/scripts/api_diff.sh"

pkg="$scratch/pkg"
mkdir -p "$pkg"
printf 'name: dart_smb2\nversion: 9.9.9\n' > "$pkg/pubspec.yaml"

report() { # file, breaking lines, non-breaking lines
  {
    printf '# API Changes Report\n\n## Report\n\n'
    if [[ -n "$2" ]]; then
      printf '### \xf0\x9f\x9a\xa8 BREAKING CHANGES\n\n * Changelist:\n     * Class Smb2Pool\n%s\n\n' "$2"
    fi
    if [[ -n "$3" ]]; then
      printf '### \xf0\x9f\x86\x95 Non-Breaking Changes\n\n * Changelist:\n     * Class Smb2Pool\n%s\n' "$3"
    fi
  } > "$1"
}
run() { # report, changelog section; prints the exit code and the verdict
  printf '## [9.9.9]\n\n%s\n\n## [9.9.8]\n' "$2" > "$pkg/CHANGELOG.md"
  local out code=0
  out="$(cd "$pkg" && API_DIFF_REPORT="$1" bash "$script" 2>&1)" || code=$?
  printf '%s|%s' "$code" "$(grep -oE 'no breaking change|breaking changes, stated|has no \*\*Breaking\*\* part' <<<"$out" | head -1)"
}

private='         * **Super Type "_PoolCalls" removed** [(CI05)](https://example.invalid)'
added='         * **Super Type "_PoolFiles" added** [(CI04)](https://example.invalid) (minor)'
member='         * **Method "listDirectory" removed** [(CE01)](https://example.invalid)'

report "$scratch/private.md" "$private" "$added"
expect_eq "private super types only" "0|no breaking change" \
  "$(run "$scratch/private.md" '### All platforms')"

report "$scratch/member.md" "$private
$member" "$added"
expect_eq "a public member removed" "1|has no **Breaking** part" \
  "$(run "$scratch/member.md" '### All platforms')"
expect_eq "a public member removed and stated" "0|breaking changes, stated" \
  "$(run "$scratch/member.md" '**Breaking**')"

# A class the package does not export, whose methods the report nests.
mkdir -p "$pkg/lib/src/pool"
printf "export 'src/pool/pool.dart';\nexport 'src/client.dart' show Client;\n" > "$pkg/lib/dart_smb2.dart"
printf 'final class Smb2Pool {}\n' > "$pkg/lib/src/pool/pool.dart"
printf "part of 'pool.dart';\nfinal class Part {}\n" > "$pkg/lib/src/pool/part.dart"
printf 'final class Worker {\n}\n' > "$pkg/lib/src/pool/worker.dart"
inside="$private
     * Class Worker
         * **Field "debugSubRead" removed** [(CF01)](https://example.invalid)
         * Method call
             * **Parameter "buffer" removed** [(CE01)](https://example.invalid)"
report "$scratch/inside.md" "$inside" "$added"
expect_eq "a class that is not exported" "0|no breaking change" \
  "$(run "$scratch/inside.md" '### All platforms')"
report "$scratch/after.md" "$inside
     * Class Part
$member" "$added"
expect_eq "a public class after it" "1|has no **Breaking** part" \
  "$(run "$scratch/after.md" '### All platforms')"

# One that an exported file exports in turn, and one in a part that lives in
# another directory than its library.
mkdir -p "$pkg/lib/src/client"
printf "export 'handle.dart' show Handle;\nfinal class Smb2Pool {}\n" > "$pkg/lib/src/pool/pool.dart"
printf 'final class Handle {}\n' > "$pkg/lib/src/pool/handle.dart"
printf 'final class Client {}\n' > "$pkg/lib/src/client.dart"
printf "part of '../client.dart';\nfinal class Watcher {}\n" > "$pkg/lib/src/client/watcher.dart"
for class in Handle Watcher; do
  report "$scratch/$class.md" "$private
     * Class $class
$member" "$added"
  expect_eq "$class, public by a longer way" "1|has no **Breaking** part" \
    "$(run "$scratch/$class.md" '### All platforms')"
done

# As dart_apitool writes a report with nothing under the heading.
printf '## Report\n\n### \xf0\x9f\x9a\xa8 BREAKING CHANGES\n\nNo breaking changes! \xf0\x9f\x8e\x89\n\n### \xf0\x9f\x86\x95 Non-Breaking Changes\n\n * Changelist:\n     * **Package dependency "hooks" version changed** [(CD03)](https://example.invalid) (patch)\n' \
  > "$scratch/empty.md"
expect_eq "an empty heading of breaking changes" "0|no breaking change" \
  "$(run "$scratch/empty.md" '### All platforms')"

: > "$scratch/blank.md"
expect_eq "no report only warns" "0|" "$(run "$scratch/blank.md" '### All platforms')"

report "$scratch/none.md" "" "$added"
expect_eq "non-breaking changes only" "0|no breaking change" \
  "$(run "$scratch/none.md" '### All platforms')"

finish
