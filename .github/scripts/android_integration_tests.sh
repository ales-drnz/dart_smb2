#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Runs test_app/integration_test on the Android device $1, with a limit; the
# arguments after it go to flutter test.
#
# flutter test once installed the app and then said nothing until the job's
# limit, 45 minutes later (CI 51427670165); a good run takes under a minute.
# An attempt that runs for LIMIT seconds (300) without a test result is
# stopped and tried again, up to 3 attempts. One that hangs after a result,
# or fails, fails the job: that is not flutter missing the app.
#
# Run from test_app/, whose APK is already built.
set -uo pipefail

device=$1
shift
limit=${LIMIT:-300}
app=com.alesdrnz.dart_smb2_test_app
log=$(mktemp)
trap 'rm -f "$log"' EXIT

for n in 1 2 3; do
  echo "::group::Integration tests, attempt $n"
  timeout --kill-after=10 "$limit" \
    flutter test integration_test -d "$device" "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  echo "::endgroup::"
  # 124: stopped at the limit; 137: killed, as it did not stop.
  if [ "$status" -ne 124 ] && [ "$status" -ne 137 ]; then exit "$status"; fi
  # "✅ ..." and "❌ ..." with the reporter of GitHub Actions, "00:01 +3: ..."
  # with the other.
  if grep -E '✅|❌| \+[0-9]+( ~[0-9]+)?( -[0-9]+)?: ' "$log" | grep -vq ': loading '; then
    echo "::error::The integration tests started and hung."
    exit 1
  fi
  echo "::warning::No test result after ${limit}s: trying again."
  adb -s "$device" shell am force-stop "$app" || true
done
echo "::error::The integration tests never started in 3 attempts."
exit 1
