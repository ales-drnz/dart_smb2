#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# tvos_simulator_app.sh <Runner.app>: runs the app of .github/device_app in
# an Apple TV simulator, which shares the Mac's network, and waits 3 minutes
# at most for its result. The app leaves its lines in a file, since the
# system keeps what it prints.
set -euo pipefail

app="${1:?usage: tvos_simulator_app.sh <Runner.app>}"
id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
udid="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
print(next(d["udid"] for runtime, all in devices.items() if "tvOS" in runtime for d in all))')"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b
xcrun simctl install "$udid" "$app"
xcrun simctl launch "$udid" "$id"

data="$(xcrun simctl get_app_container "$udid" "$id" data)"
log=''
for _ in $(seq 90); do
  log="$(find "$data" -name smb2_app.txt 2>/dev/null | head -1)"
  if [ -n "$log" ] && grep -q '^SMB2_APP_RESULT' "$log"; then break; fi
  sleep 2
done
if [ -z "$log" ] || ! cat "$log" || ! grep -Eq '^SMB2_APP_RESULT PASS ios_\w+ 17 checks$' "$log"; then
  xcrun simctl spawn "$udid" log show --last 5m --style compact \
    --predicate 'process == "Runner"' | tail -100
  echo "::error::The app did not pass its 17 checks in the Apple TV simulator."
  exit 1
fi
