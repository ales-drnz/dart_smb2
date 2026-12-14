// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Which numbering of errno values and open flags the platform's C library
/// uses.
library;

import 'dart:io' show Platform;

import 'package:meta/meta.dart';

/// The C libraries whose errno values and open flags libsmb2 is built
/// against. Each family numbers them the same way on every architecture
/// dart_smb2 ships for.
enum LibcFamily {
  /// glibc (Linux, Tizen), bionic (Android) and musl (OpenHarmony and
  /// HarmonyOS): all three take their numbers from the Linux kernel.
  linux,

  /// Apple's libc (macOS, iOS, tvOS).
  darwin,

  /// The Windows UCRT.
  windows;

  /// The family of [operatingSystem], as `Platform.operatingSystem` names
  /// it, or `null` for a system dart_smb2 has no libsmb2 for.
  ///
  /// Flutter-OH reports `ohos` and flutter-tvos `tvos` (where
  /// `Platform.isIOS` is also true); flutter-tizen reports `linux`.
  static LibcFamily? of(String operatingSystem) => switch (operatingSystem) {
    'linux' || 'android' || 'ohos' => LibcFamily.linux,
    'macos' || 'ios' || 'tvos' => LibcFamily.darwin,
    'windows' => LibcFamily.windows,
    _ => null,
  };
}

/// The family of the running platform, `null` on one without libsmb2.
final LibcFamily? libcFamily = LibcFamily.of(Platform.operatingSystem);

/// [libcFamily], failing on a platform without libsmb2.
@internal
LibcFamily get requiredLibcFamily =>
    libcFamily ??
    (throw UnsupportedError(
      'dart_smb2: unsupported platform ${Platform.operatingSystem}',
    ));
