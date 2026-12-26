// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Smb2Pool.withFile, whose open brings the start of the file and whose
/// close is not waited for. Both kinds of pool, so any-mode.
@Tags(['integration', 'any-mode'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('head');
  late TcpProxy proxy;
  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

  for (final pipelined in [false, true]) {
    group('withFile, pipelined: $pipelined', () {
      late Smb2Pool pool;
      late String path;
      setUp(() async {
        pool = await connectPool(pipelined: pipelined);
        path = scratch.path('file_$pipelined.bin');
      });
      tearDown(() => pool.disconnect());

      Uint8List counted(int length) =>
          Uint8List.fromList(List.generate(length, (i) => i * 7 & 0xff));

      test('the start of the file costs no request of its own', () async {
        await pool.writeFile(path, counted(40000));
        final far = await connectPool(host: proxy.host, pipelined: pipelined);
        try {
          final start = await far
              .withFile(path, (file) {
                // Nothing gets through any more: the bytes are here already.
                proxy.freeze();
                return file.read(length: 16 * 1024);
              })
              .timeout(const Duration(seconds: 3));
          expect(start, counted(16 * 1024));
        } finally {
          proxy.thaw();
          await far.disconnect();
        }
      });

      test('another client deletes the file while the close travels', () async {
        await pool.writeFile(path, counted(20000));
        final far = await connectPool(host: proxy.host, pipelined: pipelined);
        try {
          await far.withFile(path, (file) => proxy.freeze());
          await pool.deleteFile(path);
        } finally {
          proxy.thaw();
          await far.disconnect();
        }
      });

      test('reads across the end of the start are whole', () async {
        final data = counted(40000);
        await pool.writeFile(path, data);
        await pool.withFile(path, (file) async {
          for (final (at, n) in [
            (0, 40000),
            (16383, 2),
            (16384, 1),
            (100, 99999),
            (39999, 5),
            (40000, 5),
          ]) {
            final end = at + n > data.length ? data.length : at + n;
            expect(
              await file.read(offset: at, length: n),
              data.sublist(at, end),
            );
          }
        });
      });

      test('still lets others delete the file after a reconnect', () async {
        await pool.writeFile(path, counted(40000));
        final far = await connectPool(host: proxy.host, pipelined: pipelined);
        try {
          await far.withFile(path, (file) async {
            proxy.drop();
            // Past the start: the file is opened again for it.
            expect(await file.read(offset: 30000, length: 10), hasLength(10));
            await pool.deleteFile(path);
          });
        } finally {
          await far.disconnect();
        }
      });

      test('a length past any file does not overflow in the start', () async {
        await pool.writeFile(path, counted(100));
        await pool.withFile(path, (file) async {
          expect(
            await file.read(offset: 1, length: 0x7fffffffffffffff),
            counted(100).sublist(1),
          );
        });
      });

      test('a cancelled call reads nothing, in the start or past it', () async {
        await pool.writeFile(path, counted(40000));
        final far = await connectPool(host: proxy.host, pipelined: pipelined);
        try {
          final before = Smb2CancelToken();
          await expectLater(
            far.withFile(path, cancelToken: before, (file) {
              before.cancel();
              return file.read(length: 10);
            }),
            throwsType(Smb2ErrorType.cancelled),
          );
          final during = Smb2CancelToken();
          await expectLater(
            far
                .withFile(path, cancelToken: during, (file) {
                  proxy.freeze();
                  final read = file.read(offset: 16000, length: 1000);
                  Timer(const Duration(milliseconds: 100), during.cancel);
                  return read;
                })
                .timeout(const Duration(seconds: 3)),
            throwsType(Smb2ErrorType.cancelled),
          );
        } finally {
          proxy.thaw();
          await far.disconnect();
        }
      });

      test('a file shorter than the start, and an empty one', () async {
        await pool.writeFile(path, counted(5));
        await pool.withFile(path, (file) async {
          expect(file.size, 5);
          expect(await file.read(length: 100), counted(5));
          expect(await file.read(offset: 5, length: 1), isEmpty);
        });
        await pool.writeFile(path, Uint8List(0));
        await pool.withFile(path, (file) async {
          expect(await file.read(length: 100), isEmpty);
        });
      });

      test('the caller may change the bytes it got', () async {
        await pool.writeFile(path, counted(100));
        await pool.withFile(path, (file) async {
          (await file.read(length: 100)).fillRange(0, 100, 0);
          expect(await file.read(length: 100), counted(100));
        });
      });

      test('a read after the callback fails', () async {
        await pool.writeFile(path, counted(20000));
        late Smb2File kept;
        await pool.withFile(path, (file) => kept = file);
        await expectLater(
          kept.read(length: 10),
          throwsType(Smb2ErrorType.state),
        );
      });

      test('with a head of 0 a read sees what the file holds now', () async {
        await pool.writeFile(path, counted(100));
        final seen = await pool.withFile(path, (file) async {
          await pool.writeFileRange(path, Uint8List(10));
          return file.read(length: 10);
        }, head: 0);
        expect(seen, Uint8List(10));
      });

      test('a file whose start another program has locked opens', () async {
        final data = counted(40000);
        await pool.writeFile(path, data);
        // This process is one, on the server's own disk.
        final local = await File(hostPath(path)).open(mode: FileMode.append);
        try {
          await local.lock(FileLock.exclusive, 0, 1000);
          // The start is refused...
          await expectLater(
            pool.readFileRange(path, length: 100),
            throwsType(Smb2ErrorType.inUse),
          );
          // ...and the rest of the file is not.
          final rest = await pool.withFile(
            path,
            (file) => file.read(offset: 20000, length: 100),
          );
          expect(rest, data.sublist(20000, 20100));
        } finally {
          await local.close();
        }
      }, tags: 'samba-only');
    });
  }
}
