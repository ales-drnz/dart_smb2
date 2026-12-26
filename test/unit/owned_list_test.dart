// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The native memory behind the lists the package returns: there as long as
/// the list, in whatever isolate, and freed with it.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_smb2/src/ffi/owned_list.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

const int _mib = 1024 * 1024;

Uint8List _make(int length, int value) {
  final buffer = malloc<Uint8>(length);
  buffer.asTypedList(length).fillRange(0, length, value);
  return ownedList(buffer, length);
}

void main() {
  // Small ones: the allocator writes its notes in them once they are freed.
  for (final length in [1000, 50000, 3 * _mib]) {
    test(
      'a list of $length bytes outlives the isolate it was made in',
      () async {
        for (var i = 1; i <= 20; i++) {
          final list = await Isolate.run(() => _make(length, i));
          final others = [for (var j = 0; j < 4; j++) _make(length, 255)];
          expect(list.every((b) => b == i), isTrue);
          expect(others, hasLength(4));
        }
      },
    );
  }

  test('the memory goes with the lists', () async {
    // 4 GiB in all, half of it from isolates that end.
    for (var i = 0; i < 64; i++) {
      expect(_make(32 * _mib, 1).last, 1);
      expect((await Isolate.run(() => _make(32 * _mib, 1))).last, 1);
    }
    expect(ProcessInfo.currentRss, lessThan(2048 * _mib));
  });

  test('a detached buffer stays with the caller', () async {
    final buffer = malloc<Uint8>(1000);
    ListOwner(buffer.asTypedList(1000), buffer, 1000).detach();
    buffer.asTypedList(1000).fillRange(0, 1000, 7);
    // Enough garbage for a collection.
    for (var i = 0; i < 64; i++) {
      expect(_make(8 * _mib, 1).first, 1);
    }
    expect(buffer.asTypedList(1000), everyElement(7));
    malloc.free(buffer);
  });
}
