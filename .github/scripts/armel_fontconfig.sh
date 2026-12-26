#!/usr/bin/env bash
# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.
#
# armel_fontconfig.sh <directory>: fontconfig and what it needs, for the
# engines of the webOS and Tizen TVs run by headless_embedder: Debian 11's
# armel packages, of the TVs' calling convention, which ask for glibc 2.29 at
# most, under Tizen 6.0's 2.30.
set -euo pipefail

out="${1:?usage: armel_fontconfig.sh <directory>}"
image=debian@sha256:e5b6442dd2e9684cf5e87d8338b5968f3b348636fc0be6d7850a381e3731a2bd
mkdir -p "$out"
docker run --rm -v "$(realpath "$out"):/out" -e OWNER="$(id -u):$(id -g)" "$image" bash -ec '
  sed -i "s#deb.debian.org#archive.debian.org#; s#security.debian.org#archive.debian.org#" /etc/apt/sources.list
  dpkg --add-architecture armel
  apt-get update -qq || true
  mkdir /debs && cd /debs
  apt-get download -qq libfontconfig1:armel libfreetype6:armel libexpat1:armel \
    libpng16-16:armel zlib1g:armel libbrotli1:armel libuuid1:armel \
    fontconfig-config fonts-dejavu-core
  for d in *.deb; do dpkg-deb -x "$d" /out; done
  chown -R "$OWNER" /out'
test -f "$out/usr/lib/arm-linux-gnueabi/libfontconfig.so.1"
