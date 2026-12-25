// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The whole-file calls that go out as one request (CREATE, READ or WRITE
/// and CLOSE in a compound), and where they fall back to a handle.
@Tags(['integration'])
library;

import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the counters are package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

const _mib = 1024 * 1024;

void main() {
  final scratch = Scratch('compound');
  late Smb2Pool pool;

  setUpAll(() async {
    scratch.create();
    pool = await connectPool(workers: 1);
  });
  tearDownAll(() async {
    await pool.disconnect();
    scratch.delete();
  });

  group('readFile', () {
    // 960 KiB is the first request of readFile.
    const first = _mib - 64 * 1024;
    for (final size in [
      0,
      1,
      4096,
      first - 1,
      first,
      first + 1,
      _mib - 1,
      _mib,
      _mib + 1,
      5 * _mib + 7,
    ]) {
      test('reads a file of $size bytes whole', () async {
        final path = scratch.path('rf_$size');
        final data = pattern(size, size % 251);
        await pool.writeFile(path, data);
        final got = await pool.readFile(path);
        expect(got.length, size);
        expect(sameBytes(got, data), isTrue);
      });
    }

    test('a small file takes one request, a larger one more', () async {
      final w = poolWorkers(pool).single;
      final path = scratch.path('rf_count');
      final before = await w.fileCompounds();
      await pool.writeFile(path, pattern(5000, 3));
      expect(await w.fileCompounds(), before + 1);
      await pool.readFile(path);
      expect(await w.fileCompounds(), before + 2);
      await pool.readFileRange(path, offset: 10, length: 100);
      expect(await w.fileCompounds(), before + 3);
      await pool.writeFileRange(path, pattern(10, 1), offset: 4);
      expect(await w.fileCompounds(), before + 4);
      // Past one write, through a handle.
      await pool.writeFile(scratch.path('rf_count_big'), pattern(20 * _mib));
      expect(await w.fileCompounds(), before + 4);
    });

    test(
      'a file the second request carries takes two, the open none',
      () async {
        final w = poolWorkers(pool).single;
        final path = scratch.path('rf_two');
        final data = pattern(5 * _mib + 7, 5);
        await pool.writeFile(path, data);
        final before = await w.fileCompounds();
        expect(sameBytes(await pool.readFile(path), data), isTrue);
        // Read at the offset where the first left off, CREATE + READ + CLOSE
        // again: no open and close of a handle around the rest.
        expect(await w.fileCompounds(), before + 2);
        expect(await w.handleCount(), 0);
      },
    );

    test('a larger file opens with its next part', () async {
      final w = poolWorkers(pool).single;
      final path = scratch.path('rf_big');
      final data = pattern(20 * _mib + 3, 7);
      await pool.writeFile(path, data);
      final before = await w.fileCompounds();
      expect(sameBytes(await pool.readFile(path), data), isTrue);
      // The first part, then the open that brings the next one.
      expect(await w.fileCompounds(), before + 2);
      expect(await w.handleCount(), 0);
    });

    test('a stream opens with its first chunk', () async {
      final w = poolWorkers(pool).single;
      final path = scratch.path('rf_stream');
      final data = pattern(3 * _mib + 5, 8);
      await pool.writeFile(path, data);
      final before = await w.fileCompounds();
      final got = await pool.streamFile(path, chunkSize: 256 * 1024).toList();
      expect(sameBytes([for (final c in got) ...c], data), isTrue);
      expect(await w.fileCompounds(), before + 1);
      expect(await w.handleCount(), 0);
    });

    test('follows a symbolic link, which one request cannot', () async {
      final data = pattern(3000, 4);
      await pool.writeFile(scratch.path('rf_target'), data);
      await pool.symlink('rf_target', scratch.path('rf_link'));
      expect(
        sameBytes(await pool.readFile(scratch.path('rf_link')), data),
        isTrue,
      );
      expect(
        sameBytes(
          await pool.readFileRange(
            scratch.path('rf_link'),
            offset: 10,
            length: 20,
          ),
          data.sublist(10, 30),
        ),
        isTrue,
      );
      expect(
        sameBytes([
          for (final c
              in await pool
                  .streamFile(scratch.path('rf_link'), start: 7, end: 2000)
                  .toList())
            ...c,
        ], data.sublist(7, 2000)),
        isTrue,
      );
    }, skip: noSymlink);

    test('a missing file fails as through a handle', () async {
      await expectLater(
        pool.readFile(scratch.path('rf_none')),
        throwsType(Smb2ErrorType.notFound),
      );
      await expectLater(
        pool.readFileRange(scratch.path('rf_none'), length: 10),
        throwsType(Smb2ErrorType.notFound),
      );
    });
  });

  group('readFileRange', () {
    final data = pattern(100000, 9);
    late String path;
    setUpAll(() async {
      path = scratch.path('rr');
      await pool.writeFile(path, data);
    });

    test('reads a range inside the file', () async {
      final got = await pool.readFileRange(path, offset: 777, length: 5000);
      expect(sameBytes(got, data.sublist(777, 5777)), isTrue);
    });

    test('stops at the end of the file', () async {
      final got = await pool.readFileRange(path, offset: 99990, length: 100);
      expect(sameBytes(got, data.sublist(99990)), isTrue);
    });

    test('is empty from the end on', () async {
      expect(
        await pool.readFileRange(path, offset: 100000, length: 10),
        isEmpty,
      );
      expect(
        await pool.readFileRange(path, offset: 200000, length: 10),
        isEmpty,
      );
    });

    test('larger than one read goes through a handle', () async {
      final big = scratch.path('rr_big');
      final bigData = pattern(20 * _mib + 10, 2);
      await pool.writeFile(big, bigData);
      final w = poolWorkers(pool).single;
      final before = await w.fileCompounds();
      final got = await pool.readFileRange(big, offset: 5, length: 20 * _mib);
      expect(sameBytes(got, bigData.sublist(5, 5 + 20 * _mib)), isTrue);
      // The open brings the range's first part.
      expect(await w.fileCompounds(), before + 1);
      expect(await w.handleCount(), 0);
    });

    test('larger than the file stops at its end, through a handle', () async {
      final big = scratch.path('rr_big2');
      final bigData = pattern(9 * _mib + 1, 3);
      await pool.writeFile(big, bigData);
      final got = await pool.readFileRange(big, offset: 7, length: 40 * _mib);
      expect(sameBytes(got, bigData.sublist(7)), isTrue);
    });
  });

  group('writeFile', () {
    test('replaces a longer file', () async {
      final path = scratch.path('wf');
      await pool.writeFile(path, pattern(50000, 1));
      final data = pattern(1000, 3);
      await pool.writeFile(path, data);
      expect(sameBytes(await pool.readFile(path), data), isTrue);
      expect((await pool.stat(path)).size, 1000);
    });

    test('creates an empty file', () async {
      final path = scratch.path('wf_empty');
      await pool.writeFile(path, Uint8List(0));
      expect((await pool.stat(path)).size, 0);
    });

    test('larger than one write goes through a handle', () async {
      final path = scratch.path('wf_big');
      final data = pattern(20 * _mib + 11, 6);
      await pool.writeFile(path, data);
      expect(sameBytes(await pool.readFile(path), data), isTrue);
    });

    test('into a missing folder fails as through a handle', () async {
      await expectLater(
        pool.writeFile(scratch.path('wf_none/x'), pattern(10)),
        throwsType(Smb2ErrorType.notFound),
      );
    });
  });

  group('writeFileRange', () {
    test('creates the file and keeps what is around the range', () async {
      final path = scratch.path('wr');
      await pool.writeFileRange(path, pattern(10, 1));
      await pool.writeFileRange(path, pattern(5, 2), offset: 20);
      final got = await pool.readFile(path);
      expect(got.length, 25);
      expect(sameBytes(got.sublist(0, 10), pattern(10, 1)), isTrue);
      expect(got.sublist(10, 20), everyElement(0));
      expect(sameBytes(got.sublist(20), pattern(5, 2)), isTrue);
      await pool.writeFileRange(path, pattern(3, 7), offset: 2);
      final again = await pool.readFile(path);
      expect(again.length, 25);
      expect(sameBytes(again.sublist(2, 5), pattern(3, 7)), isTrue);
    });
  });

  group('Smb2Client', () {
    test('reads and writes whole files and ranges, links too', () {
      final client = connectClient();
      try {
        for (final size in [0, 5000, _mib, _mib + 1, 3 * _mib + 5]) {
          final path = scratch.path('c_$size');
          final data = pattern(size, size % 13);
          client.writeFile(path, data);
          expect(sameBytes(client.readFile(path), data), isTrue);
          if (size > 10) {
            expect(
              sameBytes(
                client.readFileRange(path, offset: 3, length: 7),
                data.sublist(3, 10),
              ),
              isTrue,
            );
          }
        }
        final data = pattern(400, 5);
        client.writeFile(scratch.path('c_target'), data);
        if (noSymlink == null) {
          client.symlink('c_target', scratch.path('c_link'));
          expect(
            sameBytes(client.readFile(scratch.path('c_link')), data),
            isTrue,
          );
        }
        client.writeFileRange(
          scratch.path('c_range'),
          pattern(4, 1),
          offset: 6,
        );
        expect(client.readFile(scratch.path('c_range')).length, 10);
      } finally {
        client.disconnect();
      }
    });
  });
}
