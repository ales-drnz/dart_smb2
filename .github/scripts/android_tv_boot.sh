#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Boots the Android TV emulator of API level $1 as emulator-5554: two
# attempts of 4 minutes at most, the second with its data wiped. It is ready
# once adb reads the end of the boot twice in a row, as the adbd of the TV
# image goes away for a moment right after it.
#
# The screen is a TV's: on a phone one the system UI of the image crashes in
# a loop. Needs ANDROID_HOME, with adb and the emulator on PATH.
set -uo pipefail

api=${1:?usage: android_tv_boot.sh <api level>}
image="system-images;android-$api;android-tv;x86_64"
tools="$ANDROID_HOME/cmdline-tools/latest/bin"
yes | "$tools/sdkmanager" --licenses > /dev/null
# Command-line tools that read the SDK XML of the newer images.
"$tools/sdkmanager" --install "cmdline-tools;latest" > /dev/null
for d in "$ANDROID_HOME"/cmdline-tools/latest-*/bin; do [ -x "$d/avdmanager" ] && tools=$d; done
"$tools/sdkmanager" --install emulator platform-tools "$image" > /dev/null || exit 1

# One home for avdmanager and the emulator, which differ by default.
export ANDROID_AVD_HOME="${RUNNER_TEMP:-/tmp}/avd"
mkdir -p "$ANDROID_AVD_HOME"
echo no | "$tools/avdmanager" create avd --force -n tv --package "$image" --device tv_1080p \
  -p "$ANDROID_AVD_HOME/tv.avd"
[ -f "$ANDROID_AVD_HOME/tv.avd/config.ini" ] || { echo "::error::avdmanager made no AVD"; exit 1; }
[ -f "$ANDROID_AVD_HOME/tv.ini" ] ||
  printf 'path=%s\npath.rel=avd/tv.avd\ntarget=android-%s\n' "$ANDROID_AVD_HOME/tv.avd" "$api" \
    > "$ANDROID_AVD_HOME/tv.ini"
printf 'hw.cpu.ncore=2\n' >> "$ANDROID_AVD_HOME/tv.avd/config.ini"

booted() {
  local ok=0
  while [ $SECONDS -lt "$until" ]; do
    kill -0 "$emulator" 2> /dev/null || return 1
    if [ "$(timeout 10 adb shell getprop sys.boot_completed 2> /dev/null | tr -d '\r')" = 1 ]; then
      ok=$((ok + 1))
      [ $ok -ge 2 ] && return 0
    else
      ok=0
    fi
    sleep 3
  done
  return 1
}

log=$(mktemp)
for wipe in '' -wipe-data; do
  # shellcheck disable=SC2086 # nothing when empty
  nohup emulator -avd tv -port 5554 -no-window -gpu swiftshader_indirect -no-audio \
    -no-boot-anim -no-snapshot -camera-back none $wipe > "$log" 2>&1 &
  emulator=$!
  until=$((SECONDS + 240))
  if timeout 240 adb wait-for-device && booted; then
    for scale in window_animation_scale transition_animation_scale animator_duration_scale; do
      timeout 20 adb shell settings put global "$scale" 0 || true
    done
    echo "The TV emulator is up."
    exit 0
  fi
  echo "::warning::The TV emulator did not boot."
  tail -30 "$log"
  kill -9 "$emulator" 2> /dev/null
  timeout 20 adb kill-server || true
done
echo "::error::The TV emulator did not boot in two attempts."
exit 1
