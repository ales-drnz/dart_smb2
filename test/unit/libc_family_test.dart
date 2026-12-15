// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Which C library numbering each platform name reads as.
library;

import 'dart:io' show Platform;

import 'package:dart_smb2/src/ffi/libc_family.dart';
import 'package:test/test.dart';

void main() {
  test('every platform dart_smb2 ships for has a family', () {
    const expected = {
      'linux': LibcFamily.linux,
      'android': LibcFamily.linux,
      // Flutter-OH: musl, which numbers errno and open flags as Linux does.
      'ohos': LibcFamily.linux,
      'macos': LibcFamily.darwin,
      'ios': LibcFamily.darwin,
      // flutter-tvos, where Platform.isIOS is true as well.
      'tvos': LibcFamily.darwin,
      'windows': LibcFamily.windows,
    };
    for (final MapEntry(key: os, value: family) in expected.entries) {
      expect(LibcFamily.of(os), family, reason: os);
    }
  });

  test('a platform without libsmb2 has none', () {
    expect(LibcFamily.of('fuchsia'), isNull);
    expect(LibcFamily.of(''), isNull);
  });

  test('the running platform has one', () {
    expect(libcFamily, LibcFamily.of(Platform.operatingSystem));
    expect(requiredLibcFamily, isNotNull);
  });
}
