# Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
# All rights reserved.
# Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

# libsmb2 for LG webOS TVs, through flutter-webos
# (https://github.com/lg-flutter-webos/flutter-webos), which runs no build
# hook: the library of the release the package pins, checked against its
# SHA-256, is bundled in the app's lib/ as libdart_smb2_webos.so, which
# lib/src/ffi/webos.dart loads.
#
# The library is the one of the Tizen TVs, libsmb2_tizen-armv7l.so: webOS
# has the same ABI (ARMv7, softfp) and a newer glibc, 2.39 against 2.30.
# libsmb2-scripts runs it on both.
#
# DART_SMB2_LIBSMB2 in the environment of the build bundles another file, or
# the one of a directory of release assets, as the libsmb2 user define does
# for the hook. It must be a build of libsmb2-scripts at the release below.
#
# tool/update_libsmb2.sh writes the release and the SHA-256.
cmake_minimum_required(VERSION 3.10)
project(dart_smb2 LANGUAGES NONE)

set(DART_SMB2_RELEASE "libsmb2-r27")
set(DART_SMB2_SHA256 "d9a3f6a56b72b7f0b7ff5e77ac9fa2243bfc9af6542dbff50ebd95c97a78275a")

# flutter-webos names its target here: arm, the TVs, or arm64 with
# --target-arch arm64, which has no libsmb2. Failing now beats an app that
# bundles the 32-bit library and cannot load it.
if(FLUTTER_TARGET_PLATFORM AND NOT FLUTTER_TARGET_PLATFORM STREQUAL "webos-arm")
  message(FATAL_ERROR "dart_smb2: no libsmb2 for ${FLUTTER_TARGET_PLATFORM}; build with --target-arch arm")
endif()

set(asset "libsmb2_tizen-armv7l.so")
set(out "${CMAKE_CURRENT_BINARY_DIR}/libdart_smb2_webos.so")
set(local "$ENV{DART_SMB2_LIBSMB2}")
if(local)
  if(IS_DIRECTORY "${local}")
    set(local "${local}/${asset}")
  endif()
  if(NOT EXISTS "${local}")
    message(FATAL_ERROR "dart_smb2: DART_SMB2_LIBSMB2 points at ${local}, which does not exist")
  endif()
  configure_file("${local}" "${out}" COPYONLY)
else()
  # Downloaded once: a file already there with this checksum is kept.
  file(DOWNLOAD
    "https://github.com/ales-drnz/dart_smb2/releases/download/${DART_SMB2_RELEASE}/${asset}"
    "${out}"
    EXPECTED_HASH SHA256=${DART_SMB2_SHA256}
    TLS_VERIFY ON
    # A connection that stalls must fail the configure step, not hang it.
    INACTIVITY_TIMEOUT 60
    TIMEOUT 900
    STATUS status)
  list(GET status 0 code)
  if(NOT code EQUAL 0)
    list(GET status 1 reason)
    message(FATAL_ERROR "dart_smb2: cannot download ${asset} of ${DART_SMB2_RELEASE}: ${reason}")
  endif()
endif()

set(dart_smb2_bundled_libraries "${out}" PARENT_SCOPE)
