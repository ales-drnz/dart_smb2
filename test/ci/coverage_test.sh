#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Tests .github/scripts/coverage.sh on a made-up lib and lcov: the files the
# lcov does not hold count through the list of the ones not measured, and a
# file in neither fails, and on the repository's own list.
#
#   bash test/ci/coverage_test.sh
set -euo pipefail
source "$(dirname "$0")/harness.sh"
script="$repo_root/.github/scripts/coverage.sh"

tree="$scratch/tree"
mkdir -p "$tree"/lib/src/{a,pool,ffi}
# Four lines of code each, under a comment and an import.
body() {
  printf '%s\n' '// A comment.' "import 'dart:io';" '' 'int f() {' \
    '  final a = 1;' '  final b = 2;' '  return a + b;' '}'
}
body > "$tree/lib/src/a/measured.dart"
body > "$tree/lib/src/pool/hooks.dart"
body > "$tree/lib/src/ffi/libsmb2.g.dart"
printf '%s\n' "export 'src/a/measured.dart';" > "$tree/lib/dart_smb2.dart"

# The lcov of the measured file: two lines the VM counts, one of them hit.
# The generated bindings are there too, and are left out.
lcov="$scratch/lcov.info"
cat > "$lcov" <<LCOV
SF:/checkout/lib/src/a/measured.dart
DA:4,3
DA:7,0
end_of_record
SF:/checkout/lib/src/ffi/libsmb2.g.dart
DA:4,0
end_of_record
LCOV

list="$scratch/list"
floor="$scratch/floor"
run() { # prints the output, sets code
  code=0
  out="$(LIB_ROOT="$tree" UNMEASURED="$list" FLOOR_FILE="$floor" bash "$script" "$lcov" 2>&1)" || code=$?
}
has() { grep -qF -- "$1" <<<"$out" && echo yes || echo no; }

echo 20 > "$floor"
printf '%s\n' '# what the lcov leaves out' 'integration lib/src/pool/hooks.dart' \
  'none lib/dart_smb2.dart # exports alone' > "$list"
run
expect_eq "a complete list passes" 0 "$code"
# The lcov counts 2 of the 4 lines of code of the measured file, so the 4
# of the integration file count as 2: 1 hit of 4.
expect_eq "the integration file counts as lines not covered" yes "$(has 'lib: 25.0% (1 of 4 lines)')"
expect_eq "the integration file is named" yes "$(has 'lib/src/pool/hooks.dart: about 2 lines')"
expect_eq "the measure without it is printed" yes "$(has 'without them: 50.0% (1 of 2 lines)')"
expect_eq "its directory is at 0%" yes "$(has 'lib/src/pool: 0.0% (0 of 2)')"

echo 30 > "$floor"
run
expect_eq "under the floor fails" 1 "$code"
expect_eq "under the floor says so" yes "$(has 'under the floor of 30%')"
echo 20 > "$floor"

printf '%s\n' 'none lib/dart_smb2.dart' > "$list"
run
expect_eq "a file in neither the lcov nor the list fails" 1 "$code"
expect_eq "the file is named" yes "$(has 'lib/src/pool/hooks.dart is in no test the VM runs')"

printf '%s\n' 'integration lib/src/pool/hooks.dart' 'none lib/dart_smb2.dart' \
  'none lib/src/a/measured.dart' > "$list"
run
expect_eq "a listed file the lcov holds fails" 1 "$code"
expect_eq "it says to take it off" yes "$(has 'lib/src/a/measured.dart is listed as none')"

printf '%s\n' 'integration lib/src/pool/hooks.dart' 'none lib/dart_smb2.dart' \
  'none lib/src/gone.dart' > "$list"
run
expect_eq "a listed file that is not in lib fails" 1 "$code"

printf '%s\n' 'integration lib/src/pool/hooks.dart' 'skip lib/dart_smb2.dart' > "$list"
run
expect_eq "a kind that is neither integration nor none fails" 1 "$code"

# Two runs: the second covers the line the first missed, and counts the
# other again; each line counts once.
lcov2="$scratch/lcov2.info"
cat > "$lcov2" <<LCOV
SF:/other/checkout/lib/src/a/measured.dart
DA:4,1
DA:7,2
end_of_record
LCOV
printf '%s\n' 'integration lib/src/pool/hooks.dart' 'none lib/dart_smb2.dart' > "$list"
code=0
out="$(LIB_ROOT="$tree" UNMEASURED="$list" FLOOR_FILE="$floor" bash "$script" "$lcov" "$lcov2" 2>&1)" || code=$?
expect_eq "two lcovs pass" 0 "$code"
expect_eq "a line covered by either run counts once" yes "$(has 'lib: 50.0% (2 of 4 lines)')"

# With the integration suites, the integration files must be measured.
lcov3="$scratch/lcov3.info"
cat > "$lcov3" <<LCOV
SF:/checkout/lib/src/pool/hooks.dart
DA:4,1
DA:5,0
end_of_record
LCOV
code=0
out="$(INTEGRATION=1 LIB_ROOT="$tree" UNMEASURED="$list" FLOOR_FILE="$floor" bash "$script" "$lcov" "$lcov3" 2>&1)" || code=$?
expect_eq "with the integration lcov an integration file may be measured" 0 "$code"
expect_eq "and counts as measured" yes "$(has 'lib: 50.0% (2 of 4 lines)')"
code=0
out="$(INTEGRATION=1 LIB_ROOT="$tree" UNMEASURED="$list" FLOOR_FILE="$floor" bash "$script" "$lcov" 2>&1)" || code=$?
expect_eq "with INTEGRATION=1 an integration file not measured fails" 1 "$code"
expect_eq "it is named" yes "$(has 'lib/src/pool/hooks.dart is listed as integration, and the integration lcovs do not hold it')"

code=0
out="$(LIB_ROOT="$tree" UNMEASURED="$list" FLOOR_FILE="$floor" bash "$script" "$lcov" "$scratch/pipelined-1.info" 2>&1)" || code=$?
expect_eq "a part that is missing fails, whatever the total" 1 "$code"
expect_eq "and is named" yes "$(has 'pipelined-1.info')"

rm "$lcov"
run
expect_eq "no lcov with a floor fails" 1 "$code"

# The repository's list names files of lib the coverage reads, once each.
real="$repo_root/tool/coverage_unmeasured.txt"
missing=0
while read -r kind path; do
  [[ "$kind" == integration || "$kind" == none ]] || missing=$((missing + 1))
  [[ -f "$repo_root/$path" ]] || missing=$((missing + 1))
done < <(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$real")
expect_eq "every line of the repository's list is a kind and a file" 0 "$missing"
expect_eq "no file is listed twice" "" \
  "$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$real" | awk '{ print $2 }' | sort | uniq -d)"
finish
