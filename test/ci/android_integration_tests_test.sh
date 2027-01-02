#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# Tests .github/scripts/android_integration_tests.sh on a made-up flutter: an
# attempt that starts no test is tried again, one that hangs in a
# test or fails ends at once, and so does the sixth.
#
#   bash test/ci/android_integration_tests_test.sh
set -euo pipefail
source "$(dirname "$0")/harness.sh"
script="$repo_root/.github/scripts/android_integration_tests.sh"

# The made-up flutter does what line N of $scratch/plan says (one per run).
mkdir "$scratch/bin"
cat > "$scratch/bin/flutter" <<'CMD'
#!/usr/bin/env bash
n=$(( $(cat "$SCRATCH/runs" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$SCRATCH/runs"
echo "$*" > "$SCRATCH/args"
echo "Installing build/app/outputs/flutter-apk/app-debug.apk..."
case "$(sed -n "${n}p" "$SCRATCH/plan")" in
  mute) sleep 30 ;;
  stuck) echo "00:00 +0: loading integration_test/app_test.dart"
    echo "00:01 +0: offline libsmb2 loads"; sleep 30 ;;
  hang) echo "00:01 +1: offline libsmb2 loads"; sleep 30 ;;
  fail) echo "00:01 +0 -1: offline libsmb2 loads"; exit 1 ;;
  pass) echo "00:01 +1: offline libsmb2 loads" ;;
esac
CMD
printf '#!/usr/bin/env bash\necho "$*" >> "$SCRATCH/adb"\n' > "$scratch/bin/adb"
chmod +x "$scratch/bin/flutter" "$scratch/bin/adb"
export PATH="$scratch/bin:$PATH" SCRATCH="$scratch"

check() { # name, code, runs, what flutter does each time
  local name="$1" code="$2" runs="$3" got=0
  shift 3
  printf '%s\n' "$@" > "$scratch/plan"
  rm -f "$scratch/runs"
  LIMIT=1 bash "$script" emulator-5554 --dart-define=A=b >/dev/null 2>&1 || got=$?
  expect_eq "$name" "$code after $runs" "$got after $(cat "$scratch/runs")"
}
check "a run that passes" 0 1 pass
expect_eq "flutter gets the device and the arguments" \
  "test --reporter expanded integration_test -d emulator-5554 --dart-define=A=b" "$(cat "$scratch/args")"
check "a mute run is tried again" 0 2 mute pass
check "a run that fails is not" 1 1 fail pass
check "nor one that hangs after a result" 1 1 hang pass
rm -f "$scratch/adb"
check "nor one that hangs inside its first test" 1 1 stuck pass
expect_eq "what the app did and the device logged is asked for" \
  "-s emulator-5554 logcat -d
-s emulator-5554 root
-s emulator-5554 wait-for-device
-s emulator-5554 shell debuggerd -b \$(pidof com.alesdrnz.dart_smb2_test_app)
-s emulator-5554 logcat -d -t 2000" "$(cat "$scratch/adb")"
check "six mute runs fail" 1 6 mute mute mute mute mute mute pass
finish
