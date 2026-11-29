// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Server-side copies, the native buffers of the pool's own transfers and
/// the writes an upload keeps ahead.
@Tags(['integration'])
library;

import 'dart:io';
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
        // Chunk by chunk, in order, as the client copies it.
        expect(progress, [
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
        // Answered after the reads cut short: their buffers are back.
        for (final w in poolWorkers(pool)) {
          await w.handleCount();
          expect(w.debugHeldBuffers, 0);
        }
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
        await _eventually(() => outstanding(pool, allocated, freed) == 0);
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

  group('upload write-ahead', () {
    Future<File> localFile(String name, Uint8List data) async =>
        File('${local.path}/$name')..writeAsBytesSync(data);

    test('keeps one more write on the worker with two workers', () async {
      final pool = await connectPool();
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
        // When a write is taken, the next is already sent.
        expect(queued.take(9), everyElement(greaterThanOrEqualTo(1)));
        expect(
          sameBytes(await pool.readFile(scratch.path('wa2')), data),
          isTrue,
        );
        expect(await parts(pool, scratch.dir), isEmpty);
      } finally {
        await pool.disconnect();
      }
    });

    test('keeps none ahead with one worker', () async {
      final pool = await connectPool(workers: 1);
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
      final pool = await connectPool();
      try {
        final data = pattern(8 * _mib + 7, 4);
        final file = await localFile('wan', data);
        final spawns = Worker.debugSpawns;
        var failed = false;
        var armed = false;
        final progress = <int>[];
        final n = await pool.uploadFile(
          file.path,
          scratch.path('wan'),
          chunkSize: _mib,
          onProgress: (sent, _) {
            progress.add(sent);
            if (failed) return;
            failed = true;
            // The worker with the write sent ahead: the write after it
            // fails as a dropped connection would.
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
}

/// Waits until [condition] holds, for up to 15 seconds.
Future<void> _eventually(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 15)) fail('not within 15 s');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
