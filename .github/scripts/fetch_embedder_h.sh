#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# fetch_embedder_h.sh <directory>: Flutter's embedder.h, for
# .github/headless/headless_embedder.c, at one revision and its checksum. Its
# structs carry their size, so an engine of another version reads them too.
set -euo pipefail

rev=c197ca5199e9ee5661e865596c9c07294dfab51c
sum=94122469b254a932394bb5bb5c625317426eefd6e23d4366e32372c70ac5be37
out="${1:?usage: fetch_embedder_h.sh <directory>}/embedder.h"
curl -fsSL --retry 3 -o "$out" \
  "https://raw.githubusercontent.com/flutter/flutter/$rev/engine/src/flutter/shell/platform/embedder/embedder.h"
echo "$sum  $out" | sha256sum -c -
