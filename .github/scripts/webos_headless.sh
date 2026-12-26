#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# webos_headless.sh <work dir> <smb host>: the package as a webOS TV runs it,
# without a TV, since LG has no emulator for native apps.
#
# Builds an app with flutter-webos and LG's webOS NDK, takes it out of its
# IPK and runs it under qemu-arm on the NDK's sysroot (the TVs' glibc). The
# engine, the AOT code and the bundled libsmb2 are those of the TV;
# .github/webos/headless_embedder.c drives the engine in place of the runner,
# which needs the TV's compositor. .github/webos/main.dart talks to the
# Samba at <smb host>. Not covered: the TV's sandbox and app permissions.
#
# Needs flutter-webos and qemu-arm-static on PATH, WEBOS_FLUTTER_NDK_ENV (the
# NDK's environment file) and OVERLAY, a directory with Debian's armel
# fontconfig, which the engine links and the NDK lacks. DART_SMB2_LIBSMB2
# bundles a libsmb2 that is not released yet (webos/CMakeLists.txt).
set -euo pipefail

work="${1:?usage: webos_headless.sh <work dir> <smb host>}"
host="${2:?usage: webos_headless.sh <work dir> <smb host>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# embedder.h of the engine, at its framework revision.
FLUTTER_REV=c197ca5199e9ee5661e865596c9c07294dfab51c
EMBEDDER_H_SHA256=94122469b254a932394bb5bb5c625317426eefd6e23d4366e32372c70ac5be37

mkdir -p "$work"
work="$(cd "$work" && pwd)"
cd "$work"
curl -fsSL --retry 3 -o embedder.h \
  "https://raw.githubusercontent.com/flutter/flutter/$FLUTTER_REV/engine/src/flutter/shell/platform/embedder/embedder.h"
echo "$EMBEDDER_H_SHA256  embedder.h" | sha256sum -c -

echo "::group::The app"
flutter-webos create --platforms webos --project-name smb2_webos_check app
rm -rf app/test
cp "$root/.github/webos/main.dart" app/lib/main.dart
sed -i "s#^dependencies:#dependencies:\n  dart_smb2:\n    path: $root#" app/pubspec.yaml
# shellcheck disable=SC1090
(cd app && . "$WEBOS_FLUTTER_NDK_ENV" &&
  flutter-webos build webos --release "--dart-define=SMB2_TEST_HOST=$host")
echo "::endgroup::"

ipk="$(find "$work/app/build" -name '*.ipk' | head -1)"
mkdir -p ipk
(cd ipk && ar x "$ipk" && tar -xzf data.tar.gz)
app="$(ls -d "$work"/ipk/usr/palm/applications/*/ | head -1)"
ls -la "$app/lib"
test -f "$app/lib/libdart_smb2_webos.so"

# shellcheck disable=SC1090
(. "$WEBOS_FLUTTER_NDK_ENV"
 $CC -O1 -I"$work" "$root/.github/webos/headless_embedder.c" -L"$app/lib" -lflutter_engine \
   -Wl,-rpath,'$ORIGIN/lib' -Wl,--allow-shlib-undefined -o "$app/headless_embedder"
 mkdir -p stub
 $CC -shared -fPIC -O1 -Wl,-soname,libPmLogLib.so.3 "$root/.github/webos/pmlog_stub.c" \
   -o stub/libPmLogLib.so.3)

sysroot="$(ls -d "$(dirname "$WEBOS_FLUTTER_NDK_ENV")"/sysroots/ca9v1-*)"
# A merged /usr: the loader the binaries name is /lib/ld-linux.so.3.
[ -e "$sysroot/lib" ] || ln -s usr/lib "$sysroot/lib"
timeout 600 qemu-arm-static -L "$sysroot" \
  -E LD_LIBRARY_PATH="$work/stub:/usr/lib:/lib:$OVERLAY/usr/lib/arm-linux-gnueabi:$OVERLAY/lib/arm-linux-gnueabi" \
  -E FONTCONFIG_FILE="$OVERLAY/etc/fonts/fonts.conf" -E HOME="$work" \
  "$app/headless_embedder" 480 2>&1 | grep -v '^\[pmlog [67] ' | tee run.txt
grep -q '^SMB2_WEBOS_RESULT PASS linux_arm 17 checks$' run.txt
