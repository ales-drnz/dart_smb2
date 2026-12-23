// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Reconnects, repeats and worker deaths, driven by the workers' test-only
/// fault injection (lib/src/pool/test_hooks.dart).
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('resilience');
  late Smb2Pool pool;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  setUp(() async => pool = await connectPool(workers: 1));
  tearDown(() => pool.disconnect());

  group('repeat after reconnect', () {
    final cases = <String, Future<Object?> Function(Smb2Pool)>{
      'stat': (p) => p.stat(seedFile),
      'listDirectory': (p) => p.listDirectory(''),
      'readFile': (p) => p.readFile(seedFile),
      'readFileRange': (p) => p.readFileRange(seedFile, length: 10),
      'writeFile': (p) => p.writeFile(scratch.path('r.bin'), Uint8List(4)),
      'setFileTimes': (p) =>
          p.setFileTimes(seedFile, accessed: DateTime.utc(2022)),
      'openFile': (p) => p.openFile(seedFile).then(p.closeHandle),
    };
    for (final MapEntry(key: name, value: call) in cases.entries) {
      test('$name reconnects the worker and succeeds', () async {
        final before = poolWorkers(pool).single;
        await before.failNext(1);
        await call(pool);
        expect(identical(poolWorkers(pool).single, before), isFalse);
        expect(before.isDead, isTrue);
      });
    }

    test('mkdir that failed before it was sent is repeated', () async {
      final before = poolWorkers(pool).single;
      await before.failNext(1);
      final dir = scratch.path('mkdir_repeated');
      await pool.mkdir(dir);
      expect(identical(poolWorkers(pool).single, before), isFalse);
      expect((await pool.stat(dir)).isDirectory, isTrue);
    });
    test('parallel failures on one worker reconnect it once', () async {
      final alive = Worker.debugAlive;
      final before = poolWorkers(pool).single;
      await before.failNext(5);
      await Future.wait([for (var i = 0; i < 5; i++) pool.stat(seedFile)]);
      final after = poolWorkers(pool).single;
      expect(identical(after, before), isFalse);
      await pool.stat(seedFile);
      expect(identical(poolWorkers(pool).single, after), isTrue);
      // One replacement, no orphan workers.
      expect(Worker.debugAlive, alive);
    });
  });

  group('verified outcome', () {
    // done: the server did it and the reply was lost; not sent: the
    // connection failed first.
    for (final lost in [true, false]) {
      final how = lost ? 'done, reply lost' : 'not sent';

      Future<void> arm() async {
        final w = poolWorkers(pool).single;
        if (lost) {
          await w.loseReplyNext();
        } else {
          await w.failNext(1);
        }
      }

      test('deleteFile ($how) succeeds once the file is gone', () async {
        final path = scratch.path('vo_del_$lost');
        await pool.writeFile(path, Uint8List(3));
        await arm();
        await pool.deleteFile(path);
        expect(await pool.exists(path), isFalse);
      });

      test('mkdir and rmdir ($how) succeed', () async {
        final dir = scratch.path('vo_dir_$lost');
        await arm();
        await pool.mkdir(dir);
        expect((await pool.stat(dir)).isDirectory, isTrue);
        await arm();
        await pool.rmdir(dir);
        expect(await pool.exists(dir), isFalse);
      });

      test('rename ($how) succeeds once the file moved', () async {
        final from = scratch.path('vo_from_$lost');
        final to = scratch.path('vo_to_$lost');
        await pool.writeFile(from, Uint8List(5));
        await arm();
        await pool.rename(from, to);
        expect(await pool.exists(from), isFalse);
        expect((await pool.stat(to)).size, 5);
      });

      test('rename with overwrite ($how) replaces the file', () async {
        final from = scratch.path('vo_ofrom_$lost');
        final to = scratch.path('vo_oto_$lost');
        await pool.writeFile(from, Uint8List(7));
        await pool.writeFile(to, Uint8List(2));
        await arm();
        await pool.rename(from, to, overwrite: true);
        expect(await pool.exists(from), isFalse);
        expect((await pool.stat(to)).size, 7);
      });

      // The small one is created whole in one request; the other is written
      // to a temporary file, whose rename is the only path change.
      for (final size in [300 * 1024 + 1, 1300 * 1024 + 1]) {
        test('uploadFile of $size bytes ($how) keeps the file', () async {
          final path = scratch.path('vo_upload_${lost}_$size');
          final data = pattern(size, 4);
          final local = await Directory.systemTemp.createTemp('dart_smb2_vo');
          try {
            final source = File('${local.path}/src.bin');
            await source.writeAsBytes(data);
            await arm();
            expect(await pool.uploadFile(source.path, path), data.length);
          } finally {
            await local.delete(recursive: true);
          }
          expect(sameBytes(await pool.readFile(path), data), isTrue);
          final names = (await pool.listDirectory(scratch.dir))
              .map((e) => e.name)
              .where((n) => n.startsWith('vo_upload_${lost}_$size.part-'));
          expect(names, isEmpty);
        });
      }
    }

    test('a rename that only changes the case is not guessed', () async {
      final from = scratch.path('vo_case');
      await pool.writeFile(from, Uint8List(1));
      await poolWorkers(pool).single.failNext(1);
      await expectLater(
        pool.rename(from, scratch.path('VO_CASE')),
        throwsType(Smb2ErrorType.connection),
      );
    });
  });

  group('handles across reconnects', () {
    test('a read handle survives a reconnect another call caused', () async {
      // Two handles, so the reopened one gets an id other than its old one.
      final other = await pool.openFile(seedFile);
      final h = await pool.openFile(seedFile);
      await poolWorkers(pool).single.failNext(1);
      await pool.stat(seedFile); // reconnects the only worker
      expect((await pool.readFromHandle(h, length: 16)).length, 16);
      expect((await pool.readFromHandle(h, offset: 8, length: 8)).length, 8);
      await pool.closeHandle(h);
      await pool.closeHandle(other);
    });

    test('a failing handle read reopens and repeats', () async {
      final h = await pool.openFile(seedFile);
      await poolWorkers(pool).single.failNext(1);
      expect((await pool.readFromHandle(h, length: 4)).length, 4);
      await pool.closeHandle(h);
    });

    test(
      'a write handle reopens without truncating what was written',
      () async {
        final path = scratch.path('reopen.bin');
        final h = await pool.openFileWrite(path, truncate: true);
        await pool.writeToHandle(h, Uint8List.fromList([1, 2, 3]));
        await poolWorkers(pool).single.failNext(1);
        await pool.writeToHandle(h, Uint8List.fromList([4]), offset: 3);
        await pool.fsyncHandle(h);
        await pool.closeHandle(h);
        expect(await pool.readFile(path), [1, 2, 3, 4]);
      },
    );

    test('closeHandle during a failing read stops the reopen', () async {
      final h = await pool.openFile(seedFile);
      await poolWorkers(pool).single.failNext(1);
      final read = expectLater(
        pool.readFromHandle(h, length: 4),
        throwsA(isA<Smb2Exception>()),
      );
      await pool.closeHandle(h);
      await read;
      expect(h.isClosed, isTrue);
      await pool.stat(seedFile);
    });

    test(
      'a read of no bytes before the end fails the stream with io',
      () async {
        final stream = pool.streamFile(seedFile, chunkSize: 64 * 1024);
        await poolWorkers(pool).single.emptyReadNext();
        await expectLater(stream.drain<void>(), throwsType(Smb2ErrorType.io));
      },
    );

    test('a last chunk cut short fails the stream with io', () async {
      // One chunk for the whole file: no read follows the short one.
      final stream = pool.streamFile(seedFile);
      await poolWorkers(pool).single.shortReadNext();
      await expectLater(stream.drain<void>(), throwsType(Smb2ErrorType.io));
    });

    test('a chunk cut short before the end fails the stream with io', () async {
      final stream = pool.streamFile(seedFile, chunkSize: 64 * 1024);
      await poolWorkers(pool).single.shortReadNext();
      await expectLater(stream.drain<void>(), throwsType(Smb2ErrorType.io));
    });
  });

  group('worker death', () {
    test(
      'a killed worker fails its pending calls instead of hanging',
      () async {
        final worker = poolWorkers(pool).single;
        await worker.hangNext();
        final pending = worker.call(const Echo());
        final parallel = [
          for (var i = 0; i < 3; i++) worker.call(const Echo()),
        ];
        worker.killForTest();
        await expectLater(pending, throwsType(Smb2ErrorType.connection));
        for (final p in parallel) {
          await expectLater(p, throwsType(Smb2ErrorType.connection));
        }
        // The next pool call replaces the dead worker.
        expect((await pool.stat(seedFile)).size, seedSize);
      },
    );

    test('disconnect while a reconnect runs leaves no worker alive', () async {
      final alive = Worker.debugAlive;
      for (final delay in [0, 1, 20, 60]) {
        final p = await connectPool();
        final first = poolWorkers(p).first;
        await first.failNext(10);
        final op = p
            .stat(seedFile)
            .then<Object?>((v) => v, onError: (Object e) => e);
        await Future<void>.delayed(Duration(milliseconds: delay));
        await p.disconnect();
        // Nothing still spawning or alive once disconnect returns.
        expect(Worker.debugAlive, alive, reason: 'delay $delay');
        final outcome = await op;
        expect(
          outcome,
          anyOf(isA<Smb2Stat>(), isA<Smb2Exception>()),
          reason: 'delay $delay',
        );
        expect(
          poolWorkers(p).every((w) => w.isDead),
          isTrue,
          reason: 'delay $delay',
        );
        expect(Worker.debugAlive, alive, reason: 'delay $delay');
      }
    });

    test('a host that never answers times out instead of hanging', () async {
      // TEST-NET-1 (RFC 5737): routed nowhere.
      await expectLater(
        Smb2Pool.connect(
          host: '192.0.2.1',
          share: 'x',
          workers: 1,
          timeout: const Duration(seconds: 2),
          pipelined: pipelinedRun,
        ).timeout(const Duration(seconds: 30)),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNetworkFailure,
            'isNetworkFailure',
            isTrue,
          ),
        ),
      );
    });
  });

  group('interactive workers', () {
    late Smb2Pool split;
    setUp(() async => split = await connectPool(interactiveWorkers: 1));
    tearDown(() => split.disconnect());

    test('an open waits for its own worker, the other one idle', () async {
      final [_, bulk] = poolWorkers(split);
      await bulk.hangNext();
      final open = split.openFile(seedFile);
      await expectLater(
        open.timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      bulk.killForTest();
      await split.closeHandle(await open.timeout(const Duration(seconds: 30)));
    });

    test('a stat waits for its own worker, the other one idle', () async {
      final [interactive, _] = poolWorkers(split);
      await interactive.hangNext();
      final stat = split.stat(seedFile);
      await expectLater(
        stat.timeout(const Duration(seconds: 2)),
        throwsA(isA<TimeoutException>()),
      );
      interactive.killForTest();
      expect((await stat.timeout(const Duration(seconds: 30))).size, seedSize);
    });

    test('a second stat takes the other worker while it is idle', () async {
      final [interactive, bulk] = poolWorkers(split);
      await interactive.hangNext();
      final first = split.stat(seedFile);
      expect(interactive.load, 1);
      final second = split.stat(seedFile);
      expect(bulk.load, 1);
      expect((await second.timeout(const Duration(seconds: 5))).size, seedSize);
      interactive.killForTest();
      expect((await first.timeout(const Duration(seconds: 30))).size, seedSize);
    });

    test('but not while it is in a transfer', () async {
      final [interactive, bulk] = poolWorkers(split);
      await bulk.hangNext();
      final open = split.openFile(seedFile);
      expect(bulk.inTransfer, isTrue);
      // More of them than the other worker has calls.
      final stats = [for (var i = 0; i < 4; i++) split.stat(seedFile)];
      expect((interactive.load, bulk.load), (4, 1));
      for (final s in await Future.wait(
        stats,
      ).timeout(const Duration(seconds: 5))) {
        expect(s.size, seedSize);
      }
      bulk.killForTest();
      await split.closeHandle(await open.timeout(const Duration(seconds: 30)));
    });

    test('an upload puts its file in place on the workers of the '
        'transfers', () async {
      final [interactive, bulk] = poolWorkers(split);
      // The interactive worker answers nothing until all is uploaded.
      var free = false;
      interactive.busy(3000);
      final busy = interactive.skipped().then((_) => free = true);
      // Always a transfer on the other worker, so that it takes no short
      // call of the caller's.
      var reading = true;
      Future<void> read() async {
        while (reading) {
          await split.readFile(seedFile);
        }
      }

      final reads = [read(), read()];
      final tmp = Directory.systemTemp.createTempSync('dart_smb2_up');
      try {
        final local = File('${tmp.path}/up.bin')
          ..writeAsBytesSync(pattern(5000, 3));
        final names = [for (var i = 0; i < 6; i++) scratch.path('own_$i')];
        for (final n in names) {
          await split.uploadFile(local.path, n);
        }
        expect(bulk.inTransfer, isTrue);
        expect(free, isFalse);
        reading = false;
        await Future.wait(reads);
        await busy;
        for (final n in names) {
          expect(await split.readFile(n), pattern(5000, 3));
        }
      } finally {
        reading = false;
        tmp.deleteSync(recursive: true);
      }
    });

    test('a pool of no given size has four workers and one of them', () async {
      Future<Smb2Pool> connect({int? workers, bool pipelined = false}) =>
          Smb2Pool.connect(
            host: server.host,
            share: server.share,
            user: server.user,
            password: server.password,
            workers: workers,
            pipelined: pipelined,
          );
      for (final (pool, count, lanes) in [
        (await connect(), 5, 4),
        (await connect(workers: 1), 1, 1),
        (await connect(pipelined: true), 4, 4),
      ]) {
        expect(pool.workerCount, count);
        // As many opens at once as there are workers for them.
        final handles = [
          for (var i = 0; i < count; i++) pool.openFile(seedFile),
        ];
        expect(poolWorkers(pool).where((w) => w.load > 0), hasLength(lanes));
        for (final h in await Future.wait(handles)) {
          await pool.closeHandle(h);
        }
        await pool.disconnect();
      }
    });

    test('a stat goes to the other worker while its own is dead', () async {
      final [interactive, bulk] = poolWorkers(split);
      interactive.killForTest();
      expect((await split.stat(seedFile)).size, seedSize);
      // Served by the other worker: the dead one was not asked, so not
      // replaced.
      expect(identical(poolWorkers(split).first, interactive), isTrue);
      expect(bulk.isDead, isFalse);
    });

    test('interactiveWorkers must be less than workers', () async {
      await expectLater(
        connectPool(interactiveWorkers: 2),
        throwsType(Smb2ErrorType.invalidParam),
      );
      await expectLater(
        connectPool(interactiveWorkers: -1),
        throwsType(Smb2ErrorType.invalidParam),
      );
    });
  });
}
