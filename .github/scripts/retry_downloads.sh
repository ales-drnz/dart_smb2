#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Runs a command, and again when it failed on a download: Maven Central has
# answered 429 to the runners while Gradle fetched its plugins (CI
# 49425620737, 49519630631, 49526041417). Any other failure ends it at once,
# with the command's own exit code. Up to ATTEMPTS runs (3), WAIT seconds
# apart (60).
#
#   .github/scripts/retry_downloads.sh flutter build apk --debug
set -uo pipefail

attempts=${ATTEMPTS:-3}
wait=${WAIT:-60}
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

for ((n = 1; ; n++)); do
  "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  (( status == 0 )) && exit 0
  if ! grep -qE 'Could not (GET|HEAD|resolve)|status code (429|5[0-9][0-9])|Read timed out' "$log"; then
    exit "$status"
  fi
  if (( n >= attempts )); then
    echo "::error::A download still failed after $attempts attempts."
    exit "$status"
  fi
  echo "::warning::A download failed (attempt $n of $attempts): retrying in ${wait}s."
  sleep "$wait"
done
