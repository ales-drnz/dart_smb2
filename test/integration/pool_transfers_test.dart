// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Server-side copies, the native buffers of the pool's own transfers and
/// the writes an upload keeps ahead.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the faults and counters are package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

const _mib = 1024 * 1024;

void main() {
  final scratch = Scratch('transfers');
  late Directory local;

  setUpAll(() async {
    scratch.create();
    local = await Directory.systemTemp.createTemp('dart_smb2_transfers');
  });
  tearDownAll(() async {
    await local.delete(recursive: true);
    scratch.delete();
  });

  Future<List<String>> parts(Smb2Pool pool, String dir) async => [
    for (final e in await pool.listDirectory(dir))
      if (e.name.contains('.part-')) e.name,
  ];

  /// The buffers of the pool's transfers neither idle nor freed: held by a
  /// transfer or by a request a worker has not answered.
  int outstanding(Smb2Pool pool, int allocated, int freed) =>
      (ChunkPool.debugAllocated - allocated) -
      (ChunkPool.debugFreed - freed) -
      poolChunks(pool).idle;

  group('server-side copy', () {
    test('copies a file larger than one request on the server', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('ssc_src'), dst = scratch.path('ssc_dst');
        final data = pattern(40 * _mib + 3, 7);
        await pool.writeFile(src, data);
        final copies = Smb2Pool.debugServerCopies;
        final progress = <(int, int)>[];
        final n = await pool.copy(
          src,
          dst,
          onProgress: (c, t) => progress.add((c, t)),
        );
        expect(n, data.length);
        // 16 MiB a request: three for 40 MiB.
        expect(Smb2Pool.debugServerCopies - copies, 3);
        expect(progress, [
          (16 * _mib, data.length),
          (32 * _mib, data.length),
          (data.length, data.length),
        ]);
        expect(sameBytes(await pool.readFile(dst), data), isTrue);
        expect(serverCopyRefused(pool), isFalse);
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('an empty file is copied without a copy request', () async {
      final pool = await connectPool(workers: 1);
      try {
        final src = scratch.path('sse_src'), dst = scratch.path('sse_dst');
        await pool.writeFile(src, Uint8List(0));
        final copies = Smb2Pool.debugServerCopies;
        expect(await pool.copy(src, dst), 0);
        expect(Smb2Pool.debugServerCopies, copies);
        expect(await pool.fileSize(dst), 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('a refused copy goes through this machine, from then on', () async {
      final pool = await connectPool();
      try {
        for (final w in poolWorkers(pool)) {
          await w.refuseCopy();
        }
        final src = scratch.path('ssr_src'), dst = scratch.path('ssr_dst');
        final data = pattern(3 * _mib + 17, 3);
        await pool.writeFile(src, data);
        final copies = Smb2Pool.debugServerCopies;
        final progress = <(int, int)>[];
        final n = await pool.copy(
          src,
          dst,
          chunkSize: _mib,
          onProgress: (c, t) => progress.add((c, t)),
        );
        expect(n, data.length);
        expect(serverCopyRefused(pool), isTrue);
        expect(Smb2Pool.debugServerCopies, copies);
        // Chunk by chunk, in order, as the client copies it: the first part
        // came with the open.
        expect(progress, [
          (960 * 1024, data.length),
          (_mib, data.length),
          (2 * _mib, data.length),
          (3 * _mib, data.length),
          (data.length, data.length),
        ]);
        expect(sameBytes(await pool.readFile(dst), data), isTrue);
        // The next copy does not ask the server again.
        final again = await pool.copy(src, scratch.path('ssr_again'));
        expect(again, data.length);
        expect(
          sameBytes(await pool.readFile(scratch.path('ssr_again')), data),
          isTrue,
        );
        for (final w in poolWorkers(pool)) {
          expect(await w.handleCount(), 0);
        }
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('a copy cancelled between requests leaves nothing behind', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('ssx_src'), dst = scratch.path('ssx_dst');
        await pool.writeFile(src, pattern(40 * _mib, 1));
        final token = Smb2CancelToken();
        final progress = <int>[];
        await expectLater(
          pool.copy(
            src,
            dst,
            cancelToken: token,
            onProgress: (c, _) {
              progress.add(c);
              token.cancel();
            },
          ),
          throwsType(Smb2ErrorType.cancelled),
        );
        expect(progress, [16 * _mib]);
        expect(await pool.exists(dst), isFalse);
        expect(await parts(pool, scratch.dir), isEmpty);
        for (final w in poolWorkers(pool)) {
          expect(await w.handleCount(), 0);
        }
        // The pool still copies on the server.
        expect(serverCopyRefused(pool), isFalse);
        expect(await pool.copy(src, dst), 40 * _mib);
      } finally {
        await pool.disconnect();
      }
    });

    test(
      'a network failure during the copy is repeated after a reconnect',
      () async {
        final pool = await connectPool(workers: 1);
        try {
          final src = scratch.path('ssn_src'), dst = scratch.path('ssn_dst');
          final data = pattern(20 * _mib, 4);
          await pool.writeFile(src, data);
          final spawns = Worker.debugSpawns;
          var failed = false;
          final n = await pool.copy(
            src,
            dst,
            onProgress: (c, _) {
              if (failed) return;
              failed = true;
              // The second request fails as a dropped connection would.
              poolWorkers(pool).single.failNext(1).ignore();
            },
          );
          expect(n, data.length);
          expect(sameBytes(await pool.readFile(dst), data), isTrue);
          expect(serverCopyRefused(pool), isFalse);
          // The failure did happen: the worker was replaced.
          expect(Worker.debugSpawns, spawns + 1);
        } finally {
          await pool.disconnect();
        }
      },
    );
  });

  group('copyTree', () {
    late Smb2Pool pool;
    setUp(() async => pool = await connectPool(workers: 3));
    tearDown(() => pool.disconnect());

    Future<void> source(String src) async {
      await pool.mkdir('$src/d/e', recursive: true);
      await pool.mkdir('$src/n');
      await pool.writeFile('$src/a', pattern(1000));
      await pool.writeFile('$src/d/b', pattern(2000, 1));
      await pool.writeFile('$src/d/e/c', pattern(3000, 2));
      await pool.writeFile('$src/n/f', pattern(500, 3));
    }

    test('merges into an existing tree and keeps what is there', () async {
      final src = scratch.path('ctm_src'), dst = scratch.path('ctm_dst');
      await source(src);
      await pool.mkdir('$dst/d', recursive: true);
      await pool.writeFile('$dst/keep', pattern(10, 9));
      await pool.writeFile('$dst/d/old', pattern(20, 8));
      expect(await pool.copyTree(src, dst), 6500);
      expect(await pool.readFile('$dst/keep'), pattern(10, 9));
      expect(await pool.readFile('$dst/d/old'), pattern(20, 8));
      expect(await pool.readFile('$dst/a'), pattern(1000));
      expect(await pool.readFile('$dst/d/b'), pattern(2000, 1));
      expect(await pool.readFile('$dst/d/e/c'), pattern(3000, 2));
      expect(await pool.readFile('$dst/n/f'), pattern(500, 3));
    });

    test('a file of the existing tree fails before it is copied', () async {
      final src = scratch.path('ctx_src'), dst = scratch.path('ctx_dst');
      await source(src);
      await pool.mkdir('$dst/d', recursive: true);
      await pool.writeFile('$dst/d/b', pattern(5, 5));
      await expectLater(
        pool.copyTree(src, dst),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      expect(await pool.readFile('$dst/d/b'), pattern(5, 5));
      expect(await parts(pool, '$dst/d'), isEmpty);
      // Overwritten when asked.
      expect(await pool.copyTree(src, dst, overwrite: true), 6500);
      expect(await pool.readFile('$dst/d/b'), pattern(2000, 1));
    });

    test('a file where a directory goes fails with notADirectory', () async {
      final src = scratch.path('ctf_src'), dst = scratch.path('ctf_dst');
      await source(src);
      await pool.mkdir(dst);
      await pool.writeFile('$dst/n', pattern(5));
      await expectLater(
        pool.copyTree(src, dst),
        throwsType(Smb2ErrorType.notADirectory),
      );
    });

    test('a destination whose parents are missing is made whole', () async {
      final src = scratch.path('ctp_src');
      await source(src);
      final dst = scratch.path('ctp_a/b/c');
      expect(await pool.copyTree(src, dst), 6500);
      expect(await pool.readFile('$dst/d/e/c'), pattern(3000, 2));
    });
  });

  group('a source that grows once its size is known', () {
    late TcpProxy proxy;
    late Smb2Pool pool;
    late Smb2Pool slow;
    setUp(() async {
      pool = await connectPool(workers: 1);
      proxy = await TcpProxy.start();
      proxy.requestDelay = const Duration(milliseconds: 400);
      slow = await connectPool(workers: 1, host: proxy.host);
    });
    tearDown(() async {
      await slow.disconnect();
      await pool.disconnect();
      await proxy.close();
    });

    test('copy returns the bytes it copied', () async {
      final src = scratch.path('grows.bin');
      final dst = scratch.path('grown.bin');
      await pool.writeFile(src, pattern(1000));
      // Once its size is known, while the request of the copy, the second,
      // is on its way.
      Future<void>? grown;
      var requests = 0;
      proxy.onRequest = (_) {
        if (++requests < 2) return;
        grown ??= pool.writeFileRange(src, pattern(500), offset: 1000);
      };
      final told = <(int, int)>[];
      final n = await slow.copy(
        src,
        dst,
        overwrite: true,
        onProgress: (copied, total) => told.add((copied, total)),
      );
      await grown;
      expect((await pool.stat(dst)).size, 1500);
      expect(n, 1500);
      expect(told, [(1500, 1500)]);
    });

    test('copyTree returns the bytes it copied', () async {
      final src = scratch.path('grows');
      final dst = scratch.path('grown');
      await pool.mkdir(src);
      for (var i = 0; i < 3; i++) {
        await pool.writeFile('$src/$i', pattern(1000));
      }
      Future<void>? grown;
      final told = <(int, int)>[];
      final n = await slow.copyTree(
        src,
        dst,
        // Told first once the tree is listed.
        onProgress: (copied, total) {
          told.add((copied, total));
          grown ??= pool.writeFileRange('$src/1', pattern(500), offset: 1000);
        },
      );
      await grown;
      expect((await pool.stat('$dst/1')).size, 1500);
      expect(n, 3500);
      expect(told, [(0, 3000), (3500, 3500)]);
    });

    test('copy tells no progress of a file emptied meanwhile', () async {
      final src = scratch.path('empties.bin');
      await pool.writeFile(src, pattern(1000));
      Future<void>? emptied;
      var requests = 0;
      proxy.onRequest = (_) {
        if (++requests < 2) return;
        emptied ??= pool.writeFile(src, Uint8List(0));
      };
      final told = <(int, int)>[];
      final n = await slow.copy(
        src,
        scratch.path('emptied.bin'),
        overwrite: true,
        onProgress: (copied, total) => told.add((copied, total)),
      );
      await emptied;
      expect(n, 0);
      // As of an empty file: a total of 0 is nothing to divide by.
      expect(told, isEmpty);
    });

    test(
      'copyTree ends its progress at its total when one has shrunk',
      () async {
        final src = scratch.path('shrinks');
        await pool.mkdir(src);
        await pool.writeFile('$src/1', pattern(3000));
        Future<void>? shrunk;
        final told = <(int, int)>[];
        final n = await slow.copyTree(
          src,
          scratch.path('shrunk'),
          onProgress: (copied, total) {
            told.add((copied, total));
            shrunk ??= pool.writeFile('$src/1', pattern(1000));
          },
        );
        await shrunk;
        expect(n, 1000);
        expect(told.first, (0, 3000));
        expect(told.last, (1000, 1000));
      },
    );
  });

  group('copyTree and rmdir in batches', () {
    const dirs = 5, each = 30;

    /// A tree of [dirs] directories with [each] small files, one empty
    /// directory and one file that is too large for a batch.
    Future<int> plant(Smb2Pool pool, String src) async {
      await pool.mkdir('$src/empty', recursive: true);
      var total = 1200 * 1024;
      await pool.writeFile('$src/large', pattern(total, 99));
      for (var d = 0; d < dirs; d++) {
        await pool.mkdir('$src/d$d');
        await Future.wait([
          for (var i = 0; i < each; i++)
            pool.writeFile('$src/d$d/f$i', pattern(d * each + i, i)),
        ]);
        for (var i = 0; i < each; i++) {
          total += d * each + i;
        }
      }
      return total;
    }

    Future<void> check(Smb2Pool pool, String dst) async {
      final names = {
        await for (final e in pool.streamDirectory(dst, recursive: true))
          e.name,
      };
      expect(names, hasLength(2 + dirs + dirs * each), reason: '$names');
      expect((await pool.stat('$dst/empty')).isDirectory, isTrue);
      expect(await pool.fileSize('$dst/large'), 1200 * 1024);
      for (var d = 0; d < dirs; d++) {
        for (var i = 0; i < each; i++) {
          expect(await pool.readFile('$dst/d$d/f$i'), pattern(d * each + i, i));
        }
      }
    }

    test('copy and remove every file, with the sum as progress', () async {
      final pool = await connectPool(workers: 3);
      try {
        final src = scratch.path('bt_src'), dst = scratch.path('bt_dst');
        final total = await plant(pool, src);
        final copies = Smb2Pool.debugServerCopies;
        final progress = <int>[];
        final n = await pool.copyTree(
          src,
          dst,
          onProgress: (c, t) {
            expect(t, total);
            progress.add(c);
          },
        );
        expect(n, total);
        expect(progress, orderedEquals([...progress]..sort()));
        expect(progress.last, total);
        // On the server, the large one too.
        expect(Smb2Pool.debugServerCopies - copies, dirs * each + 1);
        await check(pool, dst);
        // Again over it, and refused without overwrite.
        await expectLater(
          pool.copyTree(src, dst),
          throwsType(Smb2ErrorType.alreadyExists),
        );
        expect(await pool.copyTree(src, dst, overwrite: true), total);
        await check(pool, dst);
        await pool.rmdir(dst, recursive: true);
        expect(await pool.exists(dst), isFalse);
      } finally {
        await pool.disconnect();
      }
    });

    for (final overwrite in [false, true]) {
      for (final done in [false, true]) {
        test('a connection lost ${done ? 'after' : 'before'} a batch is '
            'made up for (overwrite: $overwrite)', () async {
          final pool = await connectPool();
          final id = '${overwrite}_$done';
          try {
            final src = scratch.path('bl_src_$id');
            final dst = scratch.path('bl_dst_$id');
            final total = await plant(pool, src);
            // The directories first, so that the fault meets the files.
            var armed = false;
            Future<void> arm(int copied) async {
              if (armed || copied == 0) return;
              armed = true;
              for (final w in poolWorkers(pool)) {
                (done ? w.loseReplyNext() : w.failNext(1)).ignore();
              }
            }

            final spawns = Worker.debugSpawns;
            final n = await pool.copyTree(
              src,
              dst,
              overwrite: overwrite,
              onProgress: (c, _) => arm(c),
            );
            expect(n, total);
            expect(armed, isTrue);
            expect(Worker.debugSpawns, greaterThan(spawns));
            await check(pool, dst);
            for (final w in poolWorkers(pool)) {
              await (done ? w.loseReplyNext() : w.failNext(1));
            }
            await pool.rmdir(dst, recursive: true);
            expect(await pool.exists(dst), isFalse);
          } finally {
            await pool.disconnect();
          }
        });
      }
    }

    test('a server that refuses copies gets the data from here', () async {
      final pool = await connectPool();
      try {
        for (final w in poolWorkers(pool)) {
          await w.refuseCopy();
        }
        final src = scratch.path('br_src'), dst = scratch.path('br_dst');
        final total = await plant(pool, src);
        final copies = Smb2Pool.debugServerCopies;
        expect(await pool.copyTree(src, dst), total);
        expect(Smb2Pool.debugServerCopies, copies);
        expect(serverCopyRefused(pool), isTrue);
        await check(pool, dst);
      } finally {
        await pool.disconnect();
      }
    });

    test('a cancelled copy leaves no temporary file', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('bc_src'), dst = scratch.path('bc_dst');
        await plant(pool, src);
        final token = Smb2CancelToken();
        await expectLater(
          pool.copyTree(
            src,
            dst,
            cancelToken: token,
            onProgress: (copied, _) {
              if (copied > 0) token.cancel('enough');
            },
          ),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.isCancelled,
              'cancelled',
              true,
            ),
          ),
        );
        // Nothing is under way any more: the tree can go at once.
        await for (final e in pool.streamDirectory(dst, recursive: true)) {
          expect(e.name, isNot(contains('.part-')));
        }
        await pool.rmdir(dst, recursive: true);
      } finally {
        await pool.disconnect();
      }
    });

    test('an entry that cannot be removed fails with its own error', () async {
      final pool = await connectPool();
      final other = connectClient();
      try {
        final root = scratch.path('bi');
        await pool.mkdir(root);
        for (var i = 0; i < 6; i++) {
          await pool.writeFile('$root/f$i', pattern(10));
        }
        final h = other.openFileWrite('$root/f3');
        try {
          await expectLater(
            pool.rmdir(root, recursive: true),
            throwsA(
              isA<Smb2Exception>()
                  .having((e) => e.type, 'type', Smb2ErrorType.inUse)
                  .having((e) => e.path, 'path', '$root/f3'),
            ),
          );
        } finally {
          other.closeHandle(h);
        }
        await pool.rmdir(root, recursive: true);
        expect(await pool.exists(root), isFalse);
      } finally {
        other.disconnect();
        await pool.disconnect();
      }
    });
  });

  group('small files in one request', () {
    Future<int> compounds(Smb2Pool pool) async {
      var n = 0;
      for (final w in poolWorkers(pool)) {
        n += await w.fileCompounds();
      }
      return n;
    }

    for (final size in [
      0,
      1,
      960 * 1024 - 1,
      960 * 1024,
      960 * 1024 + 1,
      _mib - 1,
      _mib,
      _mib + 1,
      2 * _mib + 5,
    ]) {
      test('$size bytes go up and come down whole', () async {
        final pool = await connectPool();
        try {
          final data = pattern(size, 6);
          final file = File('${local.path}/sm_$size')..writeAsBytesSync(data);
          final path = scratch.path('sm_$size');
          for (final (label, content) in [('new', data), ('over', data)]) {
            if (label == 'over') await pool.writeFile(path, pattern(77, 1));
            final sent = <(int, int)>[];
            expect(
              await pool.uploadFile(
                file.path,
                path,
                chunkSize: 2 * _mib,
                onProgress: (s, t) => sent.add((s, t)),
              ),
              size,
              reason: label,
            );
            if (size > 0) expect(sent.last, (size, size));
            if (size > 0 && size <= _mib) expect(sent, hasLength(1));
            expect(sameBytes(await pool.readFile(path), content), isTrue);
          }
          final got = <int>[];
          final to = '${local.path}/smd_$size';
          final n = await pool.downloadToFile(
            path,
            to,
            chunkSize: _mib,
            onProgress: (r, t) {
              expect(t, size);
              got.add(r);
            },
          );
          expect(n, size);
          if (size > 0) expect(got.last, size);
          expect(sameBytes(File(to).readAsBytesSync(), data), isTrue);
          expect(await parts(pool, scratch.dir), isEmpty);
        } finally {
          await pool.disconnect();
        }
      });
    }

    test('a new file takes one request, a replaced one no handle', () async {
      final pool = await connectPool(workers: 1);
      try {
        final file = File('${local.path}/one')..writeAsBytesSync(pattern(5000));
        final before = await compounds(pool);
        await pool.uploadFile(file.path, scratch.path('one'));
        expect(await compounds(pool) - before, 1);
        // The path is taken: a temporary file, and a rename.
        await pool.uploadFile(file.path, scratch.path('one'));
        expect(await compounds(pool) - before, 2);
      } finally {
        await pool.disconnect();
      }
    });

    for (final size in [0, 5000, _mib, _mib + 1, 5 * _mib]) {
      test('$size bytes with a time of their own', () async {
        final pool = await connectPool();
        try {
          final data = pattern(size, 3);
          final file = File('${local.path}/mt_$size')..writeAsBytesSync(data);
          final path = scratch.path('mt_$size');
          for (final (label, time) in [
            ('new', DateTime.utc(2001, 9, 9, 1, 46, 40, 500)),
            ('over', DateTime.utc(2019, 3, 4, 5, 6, 7, 0, 250)),
          ]) {
            await pool.uploadFile(file.path, path, modified: time);
            expect((await pool.stat(path)).modified, time, reason: label);
            expect(sameBytes(await pool.readFile(path), data), isTrue);
          }
          expect(await parts(pool, scratch.dir), isEmpty);
        } finally {
          await pool.disconnect();
        }
      });

      test('$size bytes without overwrite leave what is there', () async {
        final pool = await connectPool();
        try {
          final data = pattern(size, 4);
          final file = File('${local.path}/no_$size')..writeAsBytesSync(data);
          final path = scratch.path('no_$size');
          final n = await pool.uploadFile(file.path, path, overwrite: false);
          expect(n, size);
          expect(sameBytes(await pool.readFile(path), data), isTrue);
          await pool.writeFile(path, pattern(9, 1));
          final sent = <int>[];
          await expectLater(
            pool.uploadFile(
              file.path,
              path,
              overwrite: false,
              onProgress: (s, _) => sent.add(s),
            ),
            throwsType(Smb2ErrorType.alreadyExists),
          );
          expect(sent, isEmpty);
          expect(await pool.readFile(path), pattern(9, 1));
          final dir = scratch.path('no_dir_$size');
          await pool.mkdir(dir);
          await expectLater(
            pool.uploadFile(file.path, dir, overwrite: false),
            throwsType(Smb2ErrorType.alreadyExists),
          );
          expect(await parts(pool, scratch.dir), isEmpty);
        } finally {
          await pool.disconnect();
        }
      });
    }

    // Not for larger files: Samba looks for the target of a rename, then
    // renames, so of two at the same moment both may succeed.
    test('of four small uploads without overwrite one wins', () async {
      final pool = await connectPool(workers: 4);
      try {
        for (final size in [3000, _mib]) {
          final path = scratch.path('race_$size');
          final results = await Future.wait([
            for (var i = 0; i < 4; i++)
              () async {
                final file = File('${local.path}/race_${size}_$i')
                  ..writeAsBytesSync(pattern(size, i));
                try {
                  await pool.uploadFile(file.path, path, overwrite: false);
                  return i;
                } on Smb2Exception catch (e) {
                  expect(e.type, Smb2ErrorType.alreadyExists);
                  return null;
                }
              }(),
          ]);
          final won = results.nonNulls.single;
          expect(
            sameBytes(await pool.readFile(path), pattern(size, won)),
            isTrue,
          );
        }
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('what a pool read outlives the isolate it was read in', () async {
      final pool = await connectPool(workers: 1);
      try {
        final path = scratch.path('elsewhere');
        await pool.writeFile(path, pattern(1000));
        for (var i = 0; i < 10; i++) {
          expect(await _readElsewhere(path), everyElement(pattern(1000)));
        }
      } finally {
        await pool.disconnect();
      }
    });

    test('a time costs a small file no request of its own', () async {
      final pool = await connectPool(workers: 1);
      try {
        final file = File('${local.path}/dated')
          ..writeAsBytesSync(pattern(5000));
        final before = await compounds(pool);
        final path = scratch.path('dated');
        final time = DateTime.utc(2010, 1, 2);
        await pool.uploadFile(file.path, path, modified: time);
        expect(await compounds(pool) - before, 1);
        await expectLater(
          pool.uploadFile(file.path, path, overwrite: false),
          throwsType(Smb2ErrorType.alreadyExists),
        );
        expect(await compounds(pool) - before, 1);
        expect((await pool.stat(path)).modified, time);
      } finally {
        await pool.disconnect();
      }
      // Nor one that is not a compound.
      final proxy = await TcpProxy.start();
      final far = await connectPool(workers: 1, host: proxy.host);
      try {
        final file = File('${local.path}/dated')
          ..writeAsBytesSync(pattern(5000));
        final frames = _Frames();
        proxy.onRequest = frames.add;
        // What a new connection still sends goes before the count.
        await far.uploadFile(file.path, scratch.path('first'));
        final first = frames.count;
        await far.uploadFile(file.path, scratch.path('undated'));
        final undated = frames.count - first;
        await far.uploadFile(
          file.path,
          scratch.path('dated2'),
          modified: DateTime.utc(2010, 1, 2),
        );
        expect(frames.count - first - undated, undated);
      } finally {
        await far.disconnect();
        await proxy.close();
      }
    });

    test(
      'without overwrite, a file made during a large upload stays',
      () async {
        final pool = await connectPool();
        final other = await connectPool(workers: 1);
        try {
          final file = File('${local.path}/late')
            ..writeAsBytesSync(pattern(5 * _mib));
          final path = scratch.path('late');
          Future<void>? made;
          await expectLater(
            pool.uploadFile(
              file.path,
              path,
              overwrite: false,
              chunkSize: _mib,
              onProgress: (_, _) => made ??= other.writeFile(path, pattern(7)),
            ),
            throwsA(
              isA<Smb2Exception>()
                  .having((e) => e.type, 'type', Smb2ErrorType.alreadyExists)
                  .having((e) => e.path, 'path', path),
            ),
          );
          await made;
          expect(await pool.readFile(path), pattern(7));
          expect(await parts(pool, scratch.dir), isEmpty);
        } finally {
          await other.disconnect();
          await pool.disconnect();
        }
      },
    );

    test('a time before the epoch is refused before anything', () async {
      final pool = await connectPool(workers: 1);
      try {
        for (final time in [DateTime.utc(1960), DateTime.utc(1970)]) {
          await expectLater(
            pool.uploadFile('no_such_local_file', 'x', modified: time),
            throwsType(Smb2ErrorType.invalidParam),
          );
        }
      } finally {
        await pool.disconnect();
      }
    });

    test('without overwrite, a lost reply never claims the file', () async {
      final proxy = await TcpProxy.start();
      final pool = await connectPool(workers: 1, host: proxy.host);
      final direct = await connectPool(workers: 1);
      try {
        final file = File('${local.path}/lost')
          ..writeAsBytesSync(pattern(5000));
        final path = scratch.path('lost');
        proxy.holdReplies();
        final upload = pool.uploadFile(file.path, path, overwrite: false);
        final failed = expectLater(
          upload,
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.isNetworkFailure,
              'isNetworkFailure',
              isTrue,
            ),
          ),
        );
        // The server has the file, and its reply is lost.
        await eventually(() => direct.exists(path));
        proxy.drop();
        await failed;
        expect(await direct.readFile(path), pattern(5000));
        expect(await parts(direct, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
        await direct.disconnect();
        await proxy.close();
      }
    });

    test('a directory at the path is left there', () async {
      final pool = await connectPool();
      try {
        final file = File('${local.path}/dir')..writeAsBytesSync(pattern(10));
        final path = scratch.path('sm_dir');
        await pool.mkdir(path);
        await expectLater(
          pool.uploadFile(file.path, path),
          throwsA(isA<Smb2Exception>()),
        );
        expect((await pool.stat(path)).isDirectory, isTrue);
        expect(await parts(pool, scratch.dir), isEmpty);
        await expectLater(
          pool.uploadFile(file.path, scratch.path('no_such_dir/f')),
          throwsType(Smb2ErrorType.notFound),
        );
      } finally {
        await pool.disconnect();
      }
    });

    test('an upload cancelled before it started leaves nothing', () async {
      final pool = await connectPool(workers: 1);
      try {
        final file = File('${local.path}/sc')..writeAsBytesSync(pattern(9000));
        final path = scratch.path('sc');
        final skipped = await poolWorkers(pool).single.skipped();
        poolWorkers(pool).single.busy(600);
        final token = Smb2CancelToken();
        final upload = pool.uploadFile(file.path, path, cancelToken: token);
        Future<void>.delayed(
          const Duration(milliseconds: 250),
          () => token.cancel('gone'),
        ).ignore();
        await expectLater(
          upload,
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.isCancelled,
              'cancelled',
              true,
            ),
          ),
        );
        expect(await poolWorkers(pool).single.skipped(), skipped + 1);
        expect(await pool.exists(path), isFalse);
      } finally {
        await pool.disconnect();
      }
    });

    test('many at once arrive whole, and hold no buffer', () async {
      final pool = await connectPool(workers: 4);
      try {
        final allocated = ChunkPool.debugAllocated;
        final freed = ChunkPool.debugFreed;
        final dir = scratch.path('many');
        await pool.mkdir(dir);
        final files = [
          for (var i = 0; i < 60; i++)
            File('${local.path}/many$i')..writeAsBytesSync(pattern(i * 700, i)),
        ];
        await Future.wait([
          for (final (i, f) in files.indexed)
            pool.uploadFile(f.path, '$dir/$i'),
        ]);
        for (var i = 0; i < files.length; i++) {
          expect(await pool.readFile('$dir/$i'), pattern(i * 700, i));
        }
        expect(await parts(pool, dir), isEmpty);
        expect(outstanding(pool, allocated, freed), 0);
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('what a cancelled or cut short change leaves', () {
    test('a change waits for a cancelled one of the same path', () async {
      final pool = await connectPool();
      try {
        final path = scratch.path('late');
        final random = Random(5);
        for (var i = 0; i < 60; i++) {
          final token = Smb2CancelToken();
          final first = pool.writeFile(
            path,
            pattern(900 * 1024, i),
            cancelToken: token,
          );
          Timer(Duration(microseconds: random.nextInt(3000)), token.cancel);
          await first.catchError((Object _) {}, test: _isCancelled);
          final last = pattern(100 + i, i + 1);
          await pool.writeFile(path, last);
          await Future<void>.delayed(const Duration(milliseconds: 10));
          expect(await pool.readFile(path), last, reason: 'round $i');
        }
      } finally {
        await pool.disconnect();
      }
    });

    test('a cancelled upload leaves no temporary file', () async {
      final pool = await connectPool();
      try {
        final dir = scratch.path('cut');
        await pool.mkdir(dir);
        final file = File('${local.path}/cut')
          ..writeAsBytesSync(pattern(1200 * 1024, 1));
        final random = Random(6);
        await Future.wait([
          for (var i = 0; i < 120; i++)
            () async {
              final token = Smb2CancelToken();
              Timer(Duration(milliseconds: random.nextInt(60)), token.cancel);
              await pool
                  .uploadFile(file.path, '$dir/$i', cancelToken: token)
                  .catchError((Object _) => 0, test: _isCancelled);
            }(),
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(await parts(pool, dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('a disconnect leaves no temporary file', () async {
      final look = await connectPool(workers: 1);
      try {
        final dir = scratch.path('gone');
        await look.mkdir(dir);
        final small = File('${local.path}/gone_s')
          ..writeAsBytesSync(pattern(800 * 1024, 1));
        final large = File('${local.path}/gone_l')
          ..writeAsBytesSync(pattern(9 << 20, 2));
        await look.writeFile('$dir/s', pattern(10, 1));
        for (var i = 0; i < 15; i++) {
          final pool = await connectPool();
          final uploads = [
            for (final (file, to) in [(small, 's'), (large, 'l')])
              pool
                  .uploadFile(file.path, '$dir/$to')
                  .then<Object?>((_) => null, onError: (Object e) => e),
          ];
          await Future<void>.delayed(Duration(milliseconds: i));
          await pool.disconnect();
          await Future.wait(uploads);
          expect(await parts(look, dir), isEmpty, reason: 'after $i ms');
        }
      } finally {
        await look.disconnect();
      }
    });
  });

  group('native buffers of the pool', () {
    test('a download reuses them and leaves none held', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('nb_src');
        final data = pattern(8 * _mib + 5, 2);
        await pool.writeFile(src, data);
        final allocated = ChunkPool.debugAllocated;
        final freed = ChunkPool.debugFreed;
        final reused = ChunkPool.debugReused;
        for (var i = 0; i < 3; i++) {
          final out = '${local.path}/nb_$i';
          expect(
            await pool.downloadToFile(src, out, chunkSize: _mib),
            data.length,
          );
          expect(sameBytes(await File(out).readAsBytes(), data), isTrue);
        }
        // 27 chunks through at most read-ahead + 1 buffers.
        expect(ChunkPool.debugAllocated - allocated, lessThanOrEqualTo(4));
        expect(ChunkPool.debugReused - reused, greaterThan(20));
        expect(outstanding(pool, allocated, freed), 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('those of a transfer long over are freed', () async {
      final pool = await connectPool(idleCheck: const Duration(seconds: 1));
      try {
        final path = scratch.path('nbi');
        final out = '${local.path}/nbi';
        await pool.writeFile(path, pattern(6 * _mib));
        await pool.downloadToFile(path, out, chunkSize: _mib);
        expect(poolChunks(pool).idle, greaterThan(0));
        await eventually(() => poolChunks(pool).idle == 0);
        // An app that goes to the background keeps none.
        await pool.downloadToFile(path, out, chunkSize: _mib);
        expect(poolChunks(pool).idle, greaterThan(0));
        pool.pauseChecks();
        expect(poolChunks(pool).idle, 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('a cancelled download frees nothing a worker still fills', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('nbc_src');
        await pool.writeFile(src, pattern(8 * _mib, 6));
        final allocated = ChunkPool.debugAllocated;
        final freed = ChunkPool.debugFreed;
        for (var i = 0; i < 10; i++) {
          final token = Smb2CancelToken();
          await expectLater(
            pool.downloadToFile(
              src,
              '${local.path}/nbc_$i',
              chunkSize: 256 * 1024,
              cancelToken: token,
              onProgress: (_, _) => token.cancel(),
            ),
            throwsType(Smb2ErrorType.cancelled),
          );
        }
        // Once the reads cut short have ended, their buffers are back. A
        // pipelined worker answers other calls before them.
        await eventually(
          () async => poolWorkers(pool).every((w) => w.debugHeldBuffers == 0),
        );
        expect(outstanding(pool, allocated, freed), 0);
        expect(poolChunks(pool).idle, lessThanOrEqualTo(4));
        expect(File('${local.path}/nbc_0').existsSync(), isFalse);
      } finally {
        await pool.disconnect();
      }
    });

    test('a worker that dies under a download is replaced, and its buffers '
        'come back only once it has exited', () async {
      final pool = await connectPool(workers: 1);
      try {
        final src = scratch.path('nbd_src');
        final data = pattern(6 * _mib + 1, 8);
        await pool.writeFile(src, data);
        final allocated = ChunkPool.debugAllocated;
        final freed = ChunkPool.debugFreed;
        var crashed = false;
        final out = '${local.path}/nbd';
        final n = await pool.downloadToFile(
          src,
          out,
          chunkSize: _mib,
          onProgress: (_, _) {
            if (crashed) return;
            crashed = true;
            poolWorkers(pool).single.crash();
          },
        );
        expect(n, data.length);
        expect(sameBytes(await File(out).readAsBytes(), data), isTrue);
        await eventually(() => outstanding(pool, allocated, freed) == 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('a refused copy hands each read buffer to its write', () async {
      final pool = await connectPool();
      try {
        for (final w in poolWorkers(pool)) {
          await w.refuseCopy();
        }
        final src = scratch.path('nbw_src'), dst = scratch.path('nbw_dst');
        final data = pattern(12 * _mib + 9, 5);
        await pool.writeFile(src, data);
        final allocated = ChunkPool.debugAllocated;
        final freed = ChunkPool.debugFreed;
        final writes = Worker.debugBuffersFreed;
        expect(await pool.copy(src, dst, chunkSize: _mib), data.length);
        expect(sameBytes(await pool.readFile(dst), data), isTrue);
        // No write made a buffer of its own.
        expect(Worker.debugBuffersFreed, writes);
        expect(outstanding(pool, allocated, freed), 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('public reads stay the caller\'s', () async {
      final pool = await connectPool();
      try {
        final src = scratch.path('nbp_src');
        final data = pattern(3 * _mib, 1);
        await pool.writeFile(src, data);
        final allocated = ChunkPool.debugAllocated;
        final chunks = await pool.streamFile(src, chunkSize: _mib).toList();
        final whole = await pool.readFile(src);
        expect(ChunkPool.debugAllocated, allocated);
        // Kept past later transfers, which reuse the pool's buffers.
        await pool.downloadToFile(src, '${local.path}/nbp', chunkSize: _mib);
        await pool.downloadToFile(src, '${local.path}/nbp', chunkSize: _mib);
        expect(sameBytes([for (final c in chunks) ...c], data), isTrue);
        expect(sameBytes(whole, data), isTrue);
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('the buffers of a stream', () {
    late String path;
    late Uint8List data;
    setUpAll(() {
      path = scratch.path('native_stream.bin');
      data = pattern(24 * _mib + 5, 11);
      final client = connectClient();
      client
        ..writeFile(path, data)
        ..disconnect();
    });

    test('the chunks read ahead are native until they are delivered', () async {
      final pool = await connectPool();
      final before = NativeChunk.debugSingles;
      try {
        final got = StreamIterator(pool.streamFile(path));
        expect(await got.moveNext(), isTrue);
        // The listener takes its time: two chunks wait, out of the GC's way.
        await eventually(() => NativeChunk.debugSingles - before == 2);
        final all = BytesBuilder()..add(got.current);
        while (await got.moveNext()) {
          all.add(got.current);
        }
        expect(sameBytes(all.takeBytes(), data), isTrue);
        expect(NativeChunk.debugSingles, before);
      } finally {
        await pool.disconnect();
      }
    });

    test('a listener that leaves early leaves no buffer behind', () async {
      final pool = await connectPool();
      final before = NativeChunk.debugSingles;
      try {
        for (final chunks in [0, 1, 2, 3]) {
          await pool.streamFile(path).take(chunks).drain<void>();
          final paused = pool.streamFile(path).listen((_) {});
          paused.pause();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await paused.cancel();
          final token = Smb2CancelToken();
          await expectLater(
            pool.streamFile(path, cancelToken: token).map((c) {
              token.cancel();
              return c;
            }).drain<void>(),
            throwsType(Smb2ErrorType.cancelled),
          );
        }
        await eventually(() => NativeChunk.debugSingles == before);
      } finally {
        await pool.disconnect();
      }
    });

    test('a listener that pauses with a chunk waiting, then leaves', () async {
      final pool = await connectPool();
      final before = NativeChunk.debugSingles;
      try {
        late final StreamSubscription<Uint8List> sub;
        sub = pool.streamFile(path).listen((_) => sub.pause());
        await eventually(() => NativeChunk.debugSingles - before == 2);
        // The first one is out of the queue, and waits for the listener.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await sub.cancel();
        await eventually(() => NativeChunk.debugSingles == before);
      } finally {
        await pool.disconnect();
      }
    });

    test('a paused stream keeps nothing once the pool is closed', () async {
      final pool = await connectPool();
      final before = NativeChunk.debugSingles;
      final failed = Completer<Object>();
      late final StreamSubscription<Uint8List> sub;
      sub = pool
          .streamFile(path)
          .listen((_) => sub.pause(), onError: failed.complete);
      await eventually(() => NativeChunk.debugSingles - before == 2);
      await pool.disconnect();
      await eventually(() => NativeChunk.debugSingles == before);
      addTearDown(sub.cancel);
      sub.resume();
      expect(
        await failed.future,
        isA<Smb2Exception>().having((e) => e.type, 'type', Smb2ErrorType.state),
      );
    });
  });

  group('readChunks', () {
    late String path;
    late Uint8List data;
    setUpAll(() {
      path = scratch.path('chunks.bin');
      data = pattern(24 * _mib + 5, 13);
      final client = connectClient();
      client
        ..writeFile(path, data)
        ..disconnect();
    });

    test('gives every byte in order, from buffers it uses again', () async {
      final pool = await connectPool();
      try {
        final reused = ChunkPool.debugReused;
        final all = BytesBuilder();
        var busy = false;
        final n = await pool.readChunks(path, chunkSize: _mib, (bytes) async {
          expect(busy, isFalse);
          busy = true;
          await Future<void>.delayed(Duration.zero);
          all.add(bytes);
          busy = false;
        });
        expect(n, data.length);
        expect(sameBytes(all.takeBytes(), data), isTrue);
        expect(ChunkPool.debugReused - reused, greaterThan(10));
      } finally {
        await pool.disconnect();
      }
    });

    test('an error of the callback ends it, and frees the buffers', () async {
      final pool = await connectPool();
      final allocated = ChunkPool.debugAllocated;
      final freed = ChunkPool.debugFreed;
      try {
        var calls = 0;
        await expectLater(
          pool.readChunks(path, chunkSize: _mib, (_) {
            if (++calls == 3) throw StateError('boom');
          }),
          throwsStateError,
        );
        expect(calls, 3);
        await eventually(() => outstanding(pool, allocated, freed) == 0);
      } finally {
        await pool.disconnect();
      }
      expect(
        ChunkPool.debugFreed - freed,
        ChunkPool.debugAllocated - allocated,
      );
    });

    test('an error of the callback frees the reads that are done', () async {
      final pool = await connectPool();
      final allocated = ChunkPool.debugAllocated;
      final freed = ChunkPool.debugFreed;
      var calls = 0;
      await expectLater(
        pool.readChunks(path, chunkSize: _mib, (_) async {
          // Long enough for the two reads ahead to be done.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          if (++calls == 3) throw StateError('boom');
        }),
        throwsStateError,
      );
      await pool.disconnect();
      await eventually(
        () =>
            ChunkPool.debugFreed - freed ==
            ChunkPool.debugAllocated - allocated,
      );
    });

    test('an empty file, a missing one and a cancel in the callback', () async {
      final pool = await connectPool();
      try {
        final empty = scratch.path('no_chunks');
        await pool.writeFile(empty, Uint8List(0));
        expect(await pool.readChunks(empty, (_) => fail('called')), 0);
        await expectLater(
          pool.readChunks(scratch.path('missing'), (_) => fail('called')),
          throwsType(Smb2ErrorType.notFound),
        );
        final token = Smb2CancelToken();
        var calls = 0;
        await expectLater(
          pool.readChunks(path, cancelToken: token, (_) {
            calls++;
            token.cancel();
          }),
          throwsType(Smb2ErrorType.cancelled),
        );
        expect(calls, 1);
      } finally {
        await pool.disconnect();
      }
    });

    // Freed memory there would end the whole app, not fail the test.
    test('a list kept after its callback can still be read', () async {
      final pool = await connectPool();
      final kept = <Uint8List>[];
      await pool.readChunks(path, kept.add);
      await pool.disconnect();
      var sum = 0;
      for (final view in kept) {
        for (var i = 0; i < view.length; i += 4096) {
          sum += view[i];
        }
      }
      expect(sum, isPositive);
    });
  });

  group('upload write-ahead', () {
    Future<File> localFile(String name, Uint8List data) async =>
        File('${local.path}/$name')..writeAsBytesSync(data);

    test('keeps one more write on the worker with two workers', () async {
      // A server at some distance: the disk gives the next chunk before the
      // answer to a write is back.
      final proxy = await TcpProxy.start();
      addTearDown(proxy.close);
      proxy.requestDelay = const Duration(milliseconds: 100);
      final pool = await connectPool(host: proxy.host);
      try {
        final data = pattern(10 * _mib + 5, 2);
        final file = await localFile('wa2', data);
        final progress = <int>[];
        final queued = <int>[];
        final n = await pool.uploadFile(
          file.path,
          scratch.path('wa2'),
          chunkSize: _mib,
          onProgress: (sent, total) {
            progress.add(sent);
            queued.add(poolWorkers(pool).fold(0, (sum, w) => sum + w.load));
          },
        );
        expect(n, data.length);
        expect(progress, [for (var i = 1; i <= 10; i++) i * _mib, data.length]);
        // When a write is taken, the next is already sent. Two answers may
        // come together, and at the second nothing is sent for a moment.
        expect(queued.first, greaterThanOrEqualTo(1));
        expect(queued.take(9).where((n) => n > 0).length, greaterThan(3));
        expect(
          sameBytes(await pool.readFile(scratch.path('wa2')), data),
          isTrue,
        );
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('keeps none ahead with one worker that is not pipelined', () async {
      final pool = await connectPool(workers: 1, pipelined: false);
      try {
        final data = pattern(4 * _mib, 3);
        final file = await localFile('wa1', data);
        final queued = <int>[];
        await pool.uploadFile(
          file.path,
          scratch.path('wa1'),
          chunkSize: _mib,
          onProgress: (_, _) => queued.add(poolWorkers(pool).single.load),
        );
        expect(queued, everyElement(0));
        expect(
          sameBytes(await pool.readFile(scratch.path('wa1')), data),
          isTrue,
        );
      } finally {
        await pool.disconnect();
      }
    });

    test('writes sent ahead are repeated after a network failure', () async {
      // At some distance, so that the second write is on its way when the
      // first is taken, and others come after it.
      final proxy = await TcpProxy.start();
      addTearDown(proxy.close);
      proxy.requestDelay = const Duration(milliseconds: 100);
      final pool = await connectPool(host: proxy.host);
      try {
        final data = pattern(8 * _mib + 7, 4);
        final file = await localFile('wan', data);
        final spawns = Worker.debugSpawns;
        var armed = false;
        final progress = <int>[];
        final n = await pool.uploadFile(
          file.path,
          scratch.path('wan'),
          chunkSize: _mib,
          onProgress: (sent, _) {
            progress.add(sent);
            if (armed) return;
            // The worker with the write sent ahead, once there is one: the
            // write after it fails as a dropped connection would.
            for (final w in poolWorkers(pool)) {
              if (w.load > 0) {
                armed = true;
                w.failNext(1).ignore();
              }
            }
          },
        );
        expect(n, data.length);
        expect(armed, isTrue, reason: 'no write was queued on a worker');
        expect(Worker.debugSpawns, spawns + 1);
        expect(progress, orderedEquals([...progress]..sort()));
        expect(progress.last, data.length);
        expect(
          sameBytes(await pool.readFile(scratch.path('wan')), data),
          isTrue,
        );
        for (final w in poolWorkers(pool)) {
          expect(await w.handleCount(), 0);
        }
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('a write cancelled by its last progress is cancelled', () async {
      final pool = await connectPool();
      try {
        final token = Smb2CancelToken();
        await expectLater(
          pool.streamWrite(
            scratch.path('wlast'),
            Stream.value(pattern(1000)),
            cancelToken: token,
            onProgress: (_, _) => token.cancel(),
          ),
          throwsType(Smb2ErrorType.cancelled),
        );
      } finally {
        await pool.disconnect();
      }
    });

    test('a cancelled upload leaves no temporary file', () async {
      final pool = await connectPool();
      try {
        final file = await localFile('wac', pattern(6 * _mib));
        final token = Smb2CancelToken();
        await expectLater(
          pool.uploadFile(
            file.path,
            scratch.path('wac'),
            chunkSize: _mib,
            cancelToken: token,
            onProgress: (_, _) => token.cancel(),
          ),
          throwsType(Smb2ErrorType.cancelled),
        );
        expect(await pool.exists(scratch.path('wac')), isFalse);
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('round trips', () {
    late Smb2Pool pool;
    late Smb2Pool far;
    late TcpProxy proxy;
    late _Frames frames;

    setUp(() async {
      pool = await connectPool(workers: 1);
      proxy = await TcpProxy.start();
      far = await connectPool(workers: 1, host: proxy.host);
      frames = _Frames();
      proxy.onRequest = frames.add;
    });
    tearDown(() async {
      proxy.thaw();
      await far.disconnect();
      await proxy.close();
      await pool.disconnect();
    });

    /// The requests [call] sends, after one that brings the connection up.
    Future<int> requests(Future<Object?> Function() call) async {
      await far.exists(scratch.dir);
      final before = frames.count;
      await call();
      return frames.count - before;
    }

    /// A pool of one worker, whose requests reach the server late.
    Future<Smb2Pool> slowPool() async {
      final slow = await TcpProxy.start();
      addTearDown(slow.close);
      slow.requestDelay = const Duration(milliseconds: 50);
      final late = await connectPool(workers: 1, host: slow.host);
      addTearDown(late.disconnect);
      return late;
    }

    test('a stream ends without waiting for the close', () async {
      final path = scratch.path('rt_stream');
      await pool.writeFile(path, pattern(5000));
      var got = 0;
      await far
          .streamFile(path)
          .forEach((chunk) {
            got += chunk.length;
            // Nothing gets through any more.
            proxy.freeze();
          })
          .timeout(const Duration(seconds: 3));
      expect(got, 5000);
      proxy.thaw();
      // A change of the same pool waits for the close.
      await far.deleteFile(path);
      expect(await pool.exists(path), isFalse);
    });

    test('small pieces go out together while a write is on its way', () async {
      final path = scratch.path('rt_pieces');
      final data = pattern(4 * _mib + 7, 3);
      final slow = await TcpProxy.start();
      addTearDown(slow.close);
      slow.requestDelay = const Duration(milliseconds: 50);
      final late = await connectPool(workers: 1, host: slow.host);
      addTearDown(late.disconnect);
      final sent = _Frames();
      slow.onRequest = sent.add;
      // A source that uses one list for all its pieces.
      final piece = Uint8List(32 * 1024);
      Stream<Uint8List> pieces() async* {
        for (var at = 0; at < data.length; at += piece.length) {
          final n = min(piece.length, data.length - at);
          piece.setRange(0, n, data, at);
          yield Uint8List.sublistView(piece, 0, n);
        }
      }

      final progress = <int>[];
      final n = await late.streamWrite(
        path,
        pieces(),
        onProgress: (sent, _) => progress.add(sent),
      );
      expect(n, data.length);
      expect(await pool.readFile(path), data);
      // 129 pieces, and the progress still tells of each.
      expect(sent.count, lessThan(110));
      // Each has a timeout of its own, which a slow link must keep.
      expect(sent.largest, lessThan(257 * 1024));
      expect(progress, hasLength(129));
      expect(progress.last, data.length);
      expect(poolChunks(late).idle, lessThanOrEqualTo(4));
    });

    test('a write that fails ends a source of small pieces soon', () async {
      final path = scratch.path('rt_fails');
      final late = await connectPool(
        workers: 1,
        host: proxy.host,
        resumeWithin: Duration.zero,
      );
      addTearDown(late.disconnect);
      var given = 0;
      Stream<Uint8List> pieces() async* {
        for (; given < 200; given++) {
          if (given == 5) {
            proxy
              ..mode = ProxyMode.refuse
              ..drop();
          }
          yield Uint8List(100);
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      await expectLater(
        late.streamWrite(path, pieces()),
        throwsA(isA<Smb2Exception>()),
      );
      expect(given, lessThan(50));
    });

    for (final cut in [false, true]) {
      test('a source that fails${cut ? ' as the line drops' : ''} leaves what '
          'it gave before', () async {
        final path = scratch.path('rt_cut$cut');
        final slow = await TcpProxy.start();
        addTearDown(slow.close);
        slow.requestDelay = const Duration(milliseconds: 50);
        final late = await connectPool(workers: 3, host: slow.host);
        addTearDown(late.disconnect);
        Stream<Uint8List> pieces() async* {
          for (var i = 0; i < 10; i++) {
            yield Uint8List(10000)..fillRange(0, 10000, 0x41 + i);
          }
          if (cut) slow.drop();
          throw const FormatException('cut');
        }

        final progress = <int>[];
        await expectLater(
          late.streamWrite(
            path,
            pieces(),
            onProgress: (sent, _) => progress.add(sent),
          ),
          throwsFormatException,
        );
        // All of it, as soon as the call has failed.
        expect(await pool.fileSize(path), 100000);
        expect((await pool.readFile(path)).last, 0x41 + 9);
        expect(progress.last, 100000);
      });
    }

    test('a source that fails on a silent line does not hold the call '
        'for long', () async {
      final late = await connectPool(workers: 1, host: proxy.host);
      addTearDown(late.disconnect);
      Stream<Uint8List> pieces() async* {
        yield Uint8List(100);
        proxy.freeze();
        yield Uint8List(100);
        throw const FormatException('cut');
      }

      final watch = Stopwatch()..start();
      await expectLater(
        late.streamWrite(scratch.path('rt_mute'), pieces()),
        throwsFormatException,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      proxy.thaw();
    });

    test('a cancel by the progress ends the progress', () async {
      final late = await slowPool();
      final token = Smb2CancelToken();
      final progress = <int>[];
      await expectLater(
        late.streamWrite(
          scratch.path('rt_stop'),
          Stream.fromIterable([for (var i = 0; i < 6; i++) Uint8List(1000)]),
          cancelToken: token,
          onProgress: (sent, _) {
            progress.add(sent);
            if (progress.length == 2) token.cancel();
          },
        ),
        throwsType(Smb2ErrorType.cancelled),
      );
      expect(progress, [1000, 2000]);
    });

    test('a piece that waits goes once the write is back', () async {
      final late = await slowPool();
      final all = Completer<void>();
      Stream<Uint8List> pieces() async* {
        yield Uint8List(100);
        yield Uint8List(100);
        // Nothing more comes until the server has both.
        await all.future;
      }

      final n = await late
          .streamWrite(
            scratch.path('rt_waits'),
            pieces(),
            onProgress: (sent, _) {
              if (sent == 200) all.complete();
            },
          )
          .timeout(const Duration(seconds: 5));
      expect(n, 200);
    });

    test('the pieces that wait are let go when the write fails', () async {
      final late = await slowPool();
      final allocated = ChunkPool.debugAllocated;
      final freed = ChunkPool.debugFreed;
      await expectLater(
        late.streamWrite(
          scratch.path('rt_let_go'),
          Stream.fromIterable([for (var i = 0; i < 6; i++) Uint8List(1000)]),
          onProgress: (_, _) => throw const FormatException('stop'),
        ),
        throwsFormatException,
      );
      await eventually(() async => outstanding(late, allocated, freed) == 0);
    });

    test('a source may wait for the progress of what it gave', () async {
      final path = scratch.path('rt_lockstep');
      var taken = Completer<void>();
      Stream<Uint8List> pieces() async* {
        for (var i = 0; i < 5; i++) {
          taken = Completer<void>();
          yield Uint8List(100);
          await taken.future;
        }
      }

      final n = await far
          .streamWrite(path, pieces(), onProgress: (_, _) => taken.complete())
          .timeout(const Duration(seconds: 5));
      expect(n, 500);
    });

    test('a write that fails ends a source that gives no more', () async {
      final path = scratch.path('rt_idle');
      final late = await connectPool(
        workers: 1,
        host: proxy.host,
        resumeWithin: Duration.zero,
      );
      addTearDown(late.disconnect);
      Stream<Uint8List> pieces() async* {
        yield Uint8List(100);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        proxy
          ..mode = ProxyMode.refuse
          ..drop();
        yield Uint8List(100);
        await Future<void>.delayed(const Duration(seconds: 20));
      }

      await expectLater(
        late.streamWrite(path, pieces()).timeout(const Duration(seconds: 10)),
        throwsA(isA<Smb2Exception>()),
      );
    });

    test('a small file is copied in one batch', () async {
      final from = scratch.path('rt_from'), to = scratch.path('rt_to');
      final data = pattern(20000, 5);
      await pool.writeFile(from, data);
      final copies = Smb2Pool.debugServerCopies;
      final progress = <(int, int)>[];
      final n = await requests(
        () => far.copy(
          from,
          to,
          onProgress: (copied, total) => progress.add((copied, total)),
        ),
      );
      // Seven with Samba, and nine one step after the other. ksmbd has two
      // of them sent again, which makes nine too.
      expect(n, lessThan(server.kind == ServerKind.ksmbd ? 10 : 9));
      expect(progress, [(data.length, data.length)]);
      expect(Smb2Pool.debugServerCopies - copies, 1);
      expect(await pool.readFile(to), data);
      expect(await parts(pool, scratch.dir), isEmpty);
      await expectLater(
        far.copy(from, to),
        throwsType(Smb2ErrorType.alreadyExists),
      );
    });

    test('a small copy that the server refuses is made all the same', () async {
      final from = scratch.path('rt_ref'), to = scratch.path('rt_ref_to');
      final data = pattern(20000, 6);
      await pool.writeFile(from, data);
      final late = await connectPool();
      addTearDown(late.disconnect);
      for (final w in poolWorkers(late)) {
        await w.refuseCopy();
      }
      expect(await late.copy(from, to), data.length);
      expect(await pool.readFile(to), data);
    });

    test('a refused small copy does not ask the server again', () async {
      final from = scratch.path('rt_ask'), to = scratch.path('rt_ask_to');
      final data = pattern(20000, 6);
      await pool.writeFile(from, data);
      for (final w in poolWorkers(far)) {
        await w.refuseCopy();
      }
      // The first finds it out with no more requests than the next.
      final first = await requests(() => far.copy(from, to));
      expect(far.serverCopyRefusedForTest, isTrue);
      expect(await requests(() => far.copy(from, '${to}2')), first);
      expect(await pool.readFile(to), data);
      expect(await pool.readFile('${to}2'), data);
    });

    test('a small copy into a missing directory fails', () async {
      final from = scratch.path('rt_lost');
      await pool.writeFile(from, pattern(20000, 6));
      // The two looks, the batch's opens and close, then the one that tells
      // why and the removal of what it may have left.
      expect(
        await requests(
          () => expectLater(
            far.copy(from, scratch.path('rt_none/to')),
            throwsType(Smb2ErrorType.notFound),
          ),
        ),
        lessThanOrEqualTo(8),
      );
    });

    test('a small copy over a directory fails, and is not made again '
        'to tell', () async {
      final from = scratch.path('rt_over'), to = scratch.path('rt_over_dir');
      await pool.writeFile(from, pattern(20000, 6));
      await pool.mkdir(to);
      expect(
        await requests(
          () => expectLater(
            far.copy(from, to, overwrite: true),
            throwsA(
              isA<Smb2Exception>().having(
                (e) => e.type,
                'type',
                anyOf(
                  Smb2ErrorType.alreadyExists,
                  Smb2ErrorType.accessDenied,
                  Smb2ErrorType.io,
                ),
              ),
            ),
          ),
        ),
        lessThanOrEqualTo(server.kind == ServerKind.ksmbd ? 14 : 11),
      );
      expect((await pool.stat(to)).isDirectory, isTrue);
      expect(await parts(pool, scratch.dir), isEmpty);
    });

    test(
      'a small copy over a file in use fails, and is not made again '
      'to tell',
      () async {
        final from = scratch.path('rt_busy'), to = scratch.path('rt_busy_to');
        final data = pattern(20000, 6);
        await pool.writeFile(from, data);
        await pool.writeFile(to, pattern(10));
        // The server copies, as this one shows.
        await far.copy(from, '${to}2');
        final held = await pool.openFileWrite(to);
        expect(
          await requests(
            () => expectLater(
              far.copy(from, to, overwrite: true),
              throwsA(
                isA<Smb2Exception>().having(
                  (e) => e.type,
                  'type',
                  anyOf(Smb2ErrorType.inUse, Smb2ErrorType.accessDenied),
                ),
              ),
            ),
          ),
          lessThanOrEqualTo(11),
        );
        await pool.closeHandle(held);
        expect(await pool.fileSize(to), 10);
        expect(await parts(pool, scratch.dir), isEmpty);
        await far.copy(from, to, overwrite: true);
        expect(await pool.readFile(to), data);
      },
      skip: server.kind == ServerKind.ksmbd
          ? 'ksmbd replaces a file in use'
          : null,
    );

    test('calls next to a stream of small pieces do not wait behind larger '
        'writes', () async {
      final path = scratch.path('rt_beside');
      final slow = await TcpProxy.start();
      addTearDown(slow.close);
      slow.requestDelay = const Duration(milliseconds: 20);
      final late = await connectPool(workers: 1, host: slow.host);
      addTearDown(late.disconnect);
      var goesOn = true;
      Stream<Uint8List> pieces() async* {
        while (goesOn) {
          yield Uint8List(16 * 1024);
          await Future<void>.delayed(Duration.zero);
        }
      }

      final writing = late.streamWrite(path, pieces());
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // What waits as the first call comes still goes out as it is.
      await late.stat(scratch.dir);
      await late.stat(scratch.dir);
      final progress = <int>[];
      var bytes = 0;
      slow.onRequest = (data) => bytes += data.length;
      for (var i = 0; i < 6; i++) {
        bytes = 0;
        await late.stat(scratch.dir);
        progress.add(bytes);
      }
      goesOn = false;
      await writing;
      expect(progress, everyElement(lessThan(64 * 1024)));
    });

    test('on a slow line small pieces go out in smaller writes', () async {
      final path = scratch.path('rt_slow');
      final slow = await TcpProxy.start();
      addTearDown(slow.close);
      final late = await connectPool(
        workers: 1,
        host: slow.host,
        pipelined: false,
      );
      addTearDown(late.disconnect);
      final data = pattern(2 * _mib, 5);
      // The pieces that each write taken has carried.
      final joined = <int>[];
      var open = false;
      Timer? release;
      final n = await late.streamWrite(
        path,
        Stream.fromIterable([
          for (var at = 0; at < data.length; at += 16 * 1024)
            Uint8List.sublistView(data, at, at + 16 * 1024),
        ]),
        onProgress: (sent, _) {
          // The first is quick, and the larger ones are not.
          slow.onRequest ??= (_) {
            if (release?.isActive ?? false) return;
            slow.holdReplies();
            release = Timer(
              const Duration(milliseconds: 120),
              slow.releaseReplies,
            );
          };
          if (open) {
            joined.last++;
          } else {
            open = true;
            joined.add(1);
            scheduleMicrotask(() => open = false);
          }
        },
      );
      expect(n, data.length);
      expect(joined.reduce(max), greaterThan(4));
      expect(joined.skip(joined.length ~/ 2), everyElement(lessThan(5)));
      expect(await pool.readFile(path), data);
    }, tags: 'any-mode');

    test('a source of large pieces that fails on a silent line fails the call '
        'at once', () async {
      // Two connections, and [frames] follows one.
      proxy.onRequest = null;
      final late = await connectPool(host: proxy.host);
      addTearDown(late.disconnect);
      Stream<Uint8List> pieces() async* {
        yield Uint8List(_mib);
        proxy.freeze();
        throw const FormatException('cut');
      }

      final watch = Stopwatch()..start();
      await expectLater(
        late.streamWrite(scratch.path('rt_mute_mib'), pieces()),
        throwsFormatException,
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      proxy.thaw();
    });

    for (final upload in [false, true]) {
      test('a small ${upload ? 'upload over a file' : 'copy'} cancelled on a '
          'silent line ends in 5 seconds', () async {
        final from = scratch.path('rt_s$upload'), to = '${from}_to';
        final data = pattern(5000, 7);
        await pool.writeFile(from, data);
        if (upload) await pool.writeFile(to, data);
        final file = File('${local.path}/rt_s')..writeAsBytesSync(data);
        final late = await connectPool(workers: 1, host: proxy.host);
        addTearDown(late.disconnect);
        addTearDown(proxy.releaseReplies);
        final silent = Completer<void>();
        proxy.onRequest = (bytes) {
          // The names are in UTF-16.
          final text = String.fromCharCodes(bytes.where((b) => b != 0));
          if (silent.isCompleted || !text.contains('.part-')) return;
          proxy.holdReplies();
          silent.complete();
        };
        final token = Smb2CancelToken();
        final call = upload
            ? late.uploadFile(file.path, to, cancelToken: token)
            : late.copy(from, to, cancelToken: token);
        final ends = expectLater(call, throwsType(Smb2ErrorType.cancelled));
        await silent.future;
        final watch = Stopwatch()..start();
        token.cancel();
        await ends;
        expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      });
    }

    test('mkdir -p looks no further than the parent that is there', () async {
      final dir = scratch.path('rt_a/b/c');
      await pool.mkdir(dir, recursive: true);
      expect(await requests(() => far.mkdir('$dir/new', recursive: true)), 2);
      expect((await pool.stat('$dir/new')).isDirectory, isTrue);
      // Where more is missing it still finds how much, with a look at each
      // of the four at most, ksmbd's answers included.
      expect(
        await requests(() => far.mkdir('$dir/x/y/z', recursive: true)),
        lessThanOrEqualTo(7),
      );
      expect((await pool.stat('$dir/x/y/z')).isDirectory, isTrue);
    });
  });
}

bool _isCancelled(Object e) => e is Smb2Exception && e.isCancelled;

/// The 1000 bytes of [path] as each read of a pool gives them, from an
/// isolate that ends with them.
Future<List<Uint8List>> _readElsewhere(String path) => Isolate.run(() async {
  final pool = await connectPool(workers: 1);
  try {
    return [
      await pool.readFile(path),
      await pool.readFileRange(path, length: 1000),
      await pool.streamFile(path).single,
      await pool.withFile(path, head: 0, (file) => file.read(length: 1000)),
      await pool.withFile(path, (file) => file.read(length: 1000)),
    ];
  } finally {
    await pool.disconnect();
  }
});

/// Counts the requests a proxy passes on: each has its length in front, and
/// may come in more than one piece. The echoes are left out: a pipelined
/// worker measures its line with them now and then.
final class _Frames {
  final BytesBuilder _pending = BytesBuilder();
  int count = 0;
  int largest = 0;

  void add(List<int> data) {
    _pending.add(data);
    final all = _pending.takeBytes();
    var at = 0;
    while (all.length - at >= 4) {
      final length = all[at + 1] << 16 | all[at + 2] << 8 | all[at + 3];
      if (all.length - at < 4 + length) break;
      // The command, in the header of a message that is not sealed.
      final echo = all[at + 4 + 12] == 13 && all[at + 4 + 13] == 0;
      at += 4 + length;
      if (!echo) count++;
      largest = max(largest, length);
    }
    _pending.add(Uint8List.sublistView(all, at));
  }
}
