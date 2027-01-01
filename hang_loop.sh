#!/usr/bin/env bash
# hang_loop.sh <dir of tests> <rounds>: runs them again and again, and says what the app does when one hangs.
cd test_app; dir=$1; rounds=$2; app=com.alesdrnz.dart_smb2_test_app; hangs=0; dev=emulator-5554
adb -s $dev root >/dev/null; sleep 2; adb -s $dev wait-for-device
for n in $(seq 1 "$rounds"); do
  : > /tmp/log
  (flutter test --reporter expanded "$dir" -d $dev --dart-define=SMB2_TEST_HOST=10.0.2.2 > /tmp/log 2>&1; echo "rc=$?" >> /tmp/log) &
  for t in $(seq 1 95); do sleep 1; grep -q '^rc=' /tmp/log && break; done
  if grep -q '^rc=0' /tmp/log; then echo "round $n ok ${t}s"; continue; fi
  hangs=$((hangs+1)); echo "::group::round $n NOT OK after ${t}s"; tail -n 40 /tmp/log
  A="timeout 20 adb -s $dev shell"
  echo "-- uptime"; $A uptime; echo "adb rc=$?"
  pid=$($A pidof $app | tr -d '\r'); echo "-- pid '$pid'"; $A "ps -A -o PID,S,NAME | grep -E 'dart_smb2|surfaceflinger|system_server'"
  echo "-- sockets"; $A "cat /proc/$pid/net/tcp" | grep -i ":01BD" | head
  echo "-- threads"; $A "for t in /proc/$pid/task/*; do echo \$(cat \$t/comm) \$(cut -d' ' -f3 \$t/stat) \$(cat \$t/wchan); done"
  echo "-- focus"; $A "dumpsys window | grep -E 'mCurrentFocus|mDreaming|mAwake'"
  echo "-- stacks"; $A "debuggerd -b $pid" | grep -E '^"|^ +#0[0-6]' | head -260
  echo "-- logcat"; $A "logcat -d -t 400" | grep -E "flutter|dart_smb2|ANR|lowmem" | tail -n 60
  echo "::endgroup::"
  pkill -f "flutter_tools.snapshot test"; $A am force-stop $app; sleep 2
done
echo "RESULT $dir: $hangs hangs of $rounds"
