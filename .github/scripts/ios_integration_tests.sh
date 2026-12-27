#!/usr/bin/env bash
# Runs test_app/integration_test on the iOS simulator $1, with a watchdog;
# the arguments after it go to flutter test (the --dart-define flags of
# the server group).
#
# flutter test sometimes misses the app's VM service URL on an iOS
# simulator and then waits forever after the build
# (https://github.com/flutter/flutter/issues/181771). The CI applies its fix
# (https://github.com/flutter/flutter/pull/193142) until a stable release has
# it; this is the net below. When no test has started GRACE seconds (120)
# after the build, the attempt is stopped and retried, up to 3 attempts. The
# reporter is the one that names a test as it starts; that of GitHub Actions
# names it when it ends. An attempt whose build ends on "No Xcode build settings have
# been found", where xcodebuild -showBuildSettings did not answer in time on
# the runner (CI 49410819383 and 49423096260, no compile error), is retried
# too. A run that starts and fails still fails the job.
#
# Run from test_app/.
set -uo pipefail

udid=$1
shift
grace=${GRACE:-120}
app=com.alesdrnz.dartSmb2TestApp

attempt() {
  local log pid built=""
  log=$(mktemp)
  (flutter test --reporter expanded integration_test -d "$udid" "$@" 2>&1 | tee "$log") &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ -z "$built" ] && grep -q "Xcode build done" "$log"; then built=$(date +%s); fi
    # Test progress lines look like "00:01 +3: offline ...", after "+0: loading ...".
    if [ -n "$built" ] && ! grep -E ' \+[0-9]+( ~[0-9]+)?( -[0-9]+)?: ' "$log" | grep -vq ': loading ' &&
      [ $(($(date +%s) - built)) -gt "$grace" ]; then
      echo "::warning::No test started ${grace}s after the build (flutter/flutter#181771): retrying."
      pkill -f "flutter_tools.snapshot test" || true
      pkill -P "$pid" || true
      wait "$pid"
      xcrun simctl terminate "$udid" "$app" 2>/dev/null || true
      return 2
    fi
    sleep 5
  done
  wait "$pid"
  local status=$?
  if [ "$status" -ne 0 ] && grep -q "No Xcode build settings have been found" "$log"; then
    echo "::warning::xcodebuild gave no build settings: retrying."
    return 2
  fi
  return "$status"
}

for n in 1 2 3; do
  echo "::group::Integration tests, attempt $n"
  attempt "$@"
  status=$?
  echo "::endgroup::"
  [ "$status" -ne 2 ] && exit "$status"
done
echo "::error::The integration tests never started in 3 attempts."
exit 1
