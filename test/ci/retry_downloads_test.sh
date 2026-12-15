#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Tests .github/scripts/retry_downloads.sh on a made-up command: a download
# that failed runs again, any other failure ends at once with its own code,
# and a success after a failed download ends the retries.
#
#   bash test/ci/retry_downloads_test.sh
set -euo pipefail
source "$(dirname "$0")/harness.sh"
script="$repo_root/.github/scripts/retry_downloads.sh"

# The made-up command: prints line N of $scratch/plan (one per run) and
# exits with the code after it, counting its runs in $scratch/runs.
cmd="$scratch/cmd"
cat > "$cmd" <<'CMD'
#!/usr/bin/env bash
n=$(( $(cat "$SCRATCH/runs" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$SCRATCH/runs"
IFS='|' read -r code text < <(sed -n "${n}p" "$SCRATCH/plan")
echo "$text"
exit "$code"
CMD
chmod +x "$cmd"
export SCRATCH="$scratch"

run() { # plan lines as code|text
  printf '%s\n' "$@" > "$scratch/plan"
  rm -f "$scratch/runs"
  code=0
  out="$(WAIT=0 bash "$script" "$cmd" 2>&1)" || code=$?
  runs="$(cat "$scratch/runs")"
}

run '0|BUILD SUCCESSFUL'
expect_eq "a success runs once" "0 1" "$code $runs"

run '1|Error: the Android Gradle Plugin version is lower than the minimum'
expect_eq "another failure ends at once with its code" "1 1" "$code $runs"

run '1|Could not GET x. Received status code 429 from server' '0|BUILD SUCCESSFUL'
expect_eq "a 429 runs again, and its success ends it" "0 2" "$code $runs"

run '1|Could not resolve org.jetbrains.kotlin:kotlin-stdlib' \
  '1|Received status code 503' '1|Read timed out' '0|never reached'
expect_eq "three failed downloads end with the last code" "1 3" "$code $runs"
expect_eq "and say so" yes "$(grep -q 'still failed after 3 attempts' <<<"$out" && echo yes || echo no)"

run '1|Could not GET x. Received status code 429' '2|FAILURE: a compile error'
expect_eq "a failure that is no download ends the retries" "2 2" "$code $runs"

finish
