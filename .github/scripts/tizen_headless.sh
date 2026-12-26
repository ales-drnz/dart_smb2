#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# tizen_headless.sh <release tpk> <libsmb2-scripts> <work dir>: the app of a
# Tizen TV without the TV, whose emulator is x86 only.
#
# Takes the app out of its TPK, built from .github/device_app for arm, and
# runs its engine, AOT code and libsmb2 under qemu-arm on the C library of
# Tizen 6.0, which scripts/tizen/tizen_sysroot.py of <libsmb2-scripts>
# fetches. .github/headless/headless_embedder.c drives the engine in place of
# the runner. The app talks to the server it was built for. Not covered: the
# TV's sandbox and its privileges.
#
# Needs clang, lld and qemu-arm-static on PATH, and OVERLAY, a directory with
# Debian's armel fontconfig, which the engine links.
set -euo pipefail

tpk="$(realpath "${1:?usage: tizen_headless.sh <release tpk> <libsmb2-scripts> <work dir>}")"
scripts="$(realpath "${2:?usage: tizen_headless.sh <release tpk> <libsmb2-scripts> <work dir>}")"
work="${3:?usage: tizen_headless.sh <release tpk> <libsmb2-scripts> <work dir>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

mkdir -p "$work"
work="$(realpath "$work")"
cd "$work"
"$root/.github/scripts/fetch_embedder_h.sh" .
python3 -I -B "$scripts/scripts/tizen/tizen_sysroot.py" armv7l "$work/sysroot" > /dev/null

mkdir -p tpk app/data
unzip -q -o "$tpk" -d tpk
lib="$(dirname "$(find "$work/tpk" -name libapp.so | head -1)")"
assets="$(find "$work/tpk" -type d -name flutter_assets | head -1)"
ln -sfn "$lib" app/lib
ln -sfn "$assets" app/data/flutter_assets
ln -sfn "$(find "$work/tpk" -name icudtl.dat | head -1)" app/data/icudtl.dat
# flutter-tizen has the app look for its libraries where a TV installs it, and
# qemu -L looks for that path in the sysroot first.
id="$(sed -n 's/.* package="\([^"]*\)".*/\1/p' "$(find "$work/tpk" -name tizen-manifest.xml | head -1)" | head -1)"
mkdir -p "sysroot/opt/usr/globalapps/$id"
ln -sfn "$lib" "sysroot/opt/usr/globalapps/$id/lib"
ls -la app/lib/ "sysroot/opt/usr/globalapps/$id/lib/"

clang --target=armv7l-tizen-linux-gnueabi "--sysroot=$work/sysroot" \
  -march=armv7-a -mfpu=neon -mfloat-abi=softfp -mthumb -fuse-ld=lld \
  -O1 -I"$work" "$root/.github/headless/headless_embedder.c" -Lapp/lib -lflutter_engine \
  -Wl,-rpath,'$ORIGIN/lib' -Wl,--allow-shlib-undefined -o app/headless_embedder

timeout 600 qemu-arm-static -L "$work/sysroot" \
  -E LD_LIBRARY_PATH="$work/app/lib:/lib:/usr/lib:$OVERLAY/usr/lib/arm-linux-gnueabi:$OVERLAY/lib/arm-linux-gnueabi" \
  -E FONTCONFIG_FILE="$OVERLAY/etc/fonts/fonts.conf" -E HOME="$work" \
  "$work/app/headless_embedder" 480 2>&1 | tee run.txt
grep -q '^SMB2_APP_RESULT PASS linux_arm 17 checks$' run.txt
