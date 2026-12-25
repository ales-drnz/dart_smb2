// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// How the pool tells, after a reconnect, that a path still leads to the
/// file it had open.
library;

// ignore: implementation_imports, package-internal
import 'package:dart_smb2/src/pool/file_identity.dart';
import 'package:test/test.dart';

FileIdentity file({
  int id = 7,
  int volume = 1,
  int created = 100,
  int written = 200,
  int size = 4096,
}) => FileIdentity(
  diskId: id,
  volumeId: volume,
  created: created,
  written: written,
  size: size,
);

void main() {
  for (final writing in [false, true]) {
    group(writing ? 'a handle that writes' : 'a handle that reads', () {
      bool same(FileIdentity a, FileIdentity b) =>
          a.isStill(b, writing: writing);

      test('the same id is the same file, though it changed', () {
        expect(same(file(), file(written: 300, size: 9000)), isTrue);
      });

      test('another id is another file, of the same size or not', () {
        expect(same(file(), file(id: 8, created: 300)), isFalse);
        expect(same(file(), file(id: 8, written: 300)), isFalse);
        expect(same(file(), file(id: 8, size: 9000)), isFalse);
      });

      test('a later creation tells nothing of a file that has not changed', () {
        expect(same(file(), file(created: 200)), isTrue);
        expect(
          same(file(), file(created: 200, written: 300, size: 9000)),
          isTrue,
        );
      });

      test('an id that does not last does not tell files apart', () {
        expect(same(file(), file(id: 8)), isTrue);
      });

      test('the volume of a disk mounted again does not tell', () {
        expect(same(file(), file(volume: 2)), isTrue);
        expect(same(file(), file(volume: 2, written: 300, size: 9000)), isTrue);
      });

      test('without ids the times tell', () {
        expect(same(file(id: 0), file(id: 0)), isTrue);
        expect(same(file(), file(id: 0)), isTrue);
      });
    });
  }

  test('the id of a deleted file, given to the next one', () {
    final next = file(created: 300, written: 300);
    expect(file().isStill(next, writing: false), isFalse);
    // Its own writes and Samba's made up creation time look the same.
    expect(file().isStill(next, writing: true), isTrue);
  });

  test('without ids, only a write may change the size and the date', () {
    final after = file(id: 0, written: 300, size: 9000);
    expect(file(id: 0).isStill(after, writing: true), isTrue);
    expect(file(id: 0).isStill(after, writing: false), isFalse);
  });
}
