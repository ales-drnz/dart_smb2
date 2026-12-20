// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the allocation is package-internal
import 'package:dart_smb2/src/ffi/allocate.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

void main() {
  group('a native buffer', () {
    test('of a size a 32-bit size_t does not hold is refused', () {
      expect(fitsNative(0x7FFFFFFF, 4), isTrue);
      expect(fitsNative(0x80000000, 4), isFalse);
      // 4 GiB + 16 would reach malloc as 16.
      expect(fitsNative((1 << 32) + 16, 4), isFalse);
      expect(fitsNative((1 << 32) + 16, 8), isTrue);
    });

    test('of a negative size is refused', () {
      expect(fitsNative(-1, 8), isFalse);
      expect(
        () => allocateBytes(-1, 'a test', 'a/b'),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.type, 'type', Smb2ErrorType.invalidParam)
              .having((e) => e.path, 'path', 'a/b'),
        ),
      );
    });

    test('of an ordinary size is allocated', () {
      final p = allocateBytes(16, 'a test');
      malloc.free(p);
    });
  });
}
