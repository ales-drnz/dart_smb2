// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Pipelined workers (`Smb2Pool.connect(pipelined: true)`): reads split
/// into sub-reads, short replies, closes and cancels with reads in flight,
/// a connection that drops under them, and a stat that does not wait for a
/// whole read; listings, opens, closes and whole-file reads in flight
/// together, with the server's replies held back by a proxy.
@Tags(['integration', 'any-mode'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

/// The single worker of [pool].
Worker worker(Smb2Pool pool) => poolWorkers(pool).single;

/// What [call] fails with; null when it does not.
Future<Object?> outcome(Future<Object?> call) =>
    call.then((_) => null, onError: (Object e) => e);

/// A call that ended because its caller gave up.
final cancelled = isA<Smb2Exception>().having(
  (e) => e.type,
  'type',
  Smb2ErrorType.cancelled,
);

/// The address space of the process, in KiB: it grows with a buffer that is
/// never freed even when nothing was written into it.
int _virtualKib() => int.parse(
  RegExp(
    r'VmSize:\s+(\d+)',
  ).firstMatch(File('/proc/self/status').readAsStringSync())!.group(1)!,
);

void main() {
  final scratch = Scratch('pipelined');
  const big = 12 * 1024 * 1024 + 4321;
  final bigData = pattern(big, 7);
  late String bigFile;
  final smallData = pattern(5000, 3);
  late String smallFile;
  // A tree to walk: six directories with a file each.
  late String tree;
  const dirs = 6;

  setUpAll(() async {
    scratch.create();
    bigFile = scratch.path('big.bin');
    smallFile = scratch.path('small.bin');
    tree = scratch.path('tree');
    final p = await connectPool(workers: 1, pipelined: false);
    try {
      await p.writeFile(bigFile, bigData);
      await p.writeFile(smallFile, smallData);
      await p.mkdir(tree);
      for (var i = 0; i < dirs; i++) {
        await p.mkdir('$tree/d$i');
        await p.writeFile('$tree/d$i/f', pattern(10, i));
      }
    } finally {
      await p.disconnect();
    }
  });
  tearDownAll(scratch.delete);

  group('one pipelined worker', () {
    late Smb2Pool pool;
    late Worker worker;
    setUp(() async {
      pool = await connectPool(workers: 1, pipelined: true);
      worker = poolWorkers(pool).single;
    });
    tearDown(() => pool.disconnect());

    test('a read longer than a sub-read comes back whole', () async {
      final (h, size) = await pool.openFileWithSize(bigFile);
      try {
        expect(size, big);
        final got = await pool.readFromHandle(h, length: big);
        expect(sameBytes(got, bigData), isTrue);
        final mid = await pool.readFromHandle(h, offset: 3000001, length: 5);
        expect(mid, bigData.sublist(3000001, 3000006));
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('short sub-reads are asked again', () async {
      await worker.shortSubReadsNext(9);
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        final got = await pool.readFromHandle(h, length: big);
        expect(got.length, big);
        expect(sameBytes(got, bigData), isTrue);
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('a read past the end stops at the end', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        final tail = await pool.readFromHandle(
          h,
          offset: big - 1500000,
          length: 4 * 1024 * 1024,
        );
        expect(tail.length, 1500000);
        expect(sameBytes(tail, bigData.sublist(big - 1500000)), isTrue);
        final none = await pool.readFromHandle(h, offset: big, length: 100);
        expect(none, isEmpty);
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('the read hooks of the sync worker work', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        await worker.emptyReadNext();
        expect(await pool.readFromHandle(h, length: 10), isEmpty);
        await worker.shortReadNext();
        expect(await pool.readFromHandle(h, length: 10), hasLength(9));
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('a close waits for the reads in flight on its handle', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      final reads = [
        for (var i = 0; i < 3; i++)
          pool.readFromHandle(h, offset: i * 4000000, length: 4000000),
      ];
      final closed = pool.closeHandle(h);
      final got = await Future.wait(reads);
      await closed;
      for (var i = 0; i < 3; i++) {
        expect(
          sameBytes(got[i], bigData.sublist(i * 4000000, (i + 1) * 4000000)),
          isTrue,
        );
      }
      expect(await worker.handleCount(), 0);
      expect(await worker.inFlight(), 0);
    });

    test('a cancelled read stops its sub-reads', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        final token = Smb2CancelToken();
        final read = pool.readFromHandle(h, length: big, cancelToken: token);
        // Cancelled once its sub-reads are out, not after a guessed delay.
        await eventually(() async => await worker.inFlight() > 0);
        token.cancel();
        await expectLater(read, throwsType(Smb2ErrorType.cancelled));
        await eventually(() async => await worker.inFlight() == 0);
        expect(worker.load, 0);
        // The worker goes on.
        final after = await pool.readFromHandle(h, length: 1000);
        expect(after, bigData.sublist(0, 1000));
      } finally {
        await pool.closeHandle(h);
      }
      expect(await worker.handleCount(), 0);
    });

    test('a stream keeps two chunks queued and yields every byte', () async {
      final out = BytesBuilder(copy: false);
      await for (final chunk in pool.streamFile(
        bigFile,
        chunkSize: 1024 * 1024 + 17,
      )) {
        out.add(chunk);
      }
      expect(sameBytes(out.takeBytes(), bigData), isTrue);
      expect(await worker.handleCount(), 0);
    });

    test('a stream left early closes its file', () async {
      await for (final _ in pool.streamFile(bigFile, chunkSize: 1 << 20)) {
        break;
      }
      await eventually(() async => await worker.handleCount() == 0);
    });

    test('stats, statvfs and echoes run beside reads', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        final read = pool.readFromHandle(h, length: big);
        final stats = await Future.wait([
          for (var i = 0; i < 100; i++) pool.stat(bigFile),
        ]);
        expect(stats.every((s) => s.size == big), isTrue);
        expect((await pool.statvfs('')).blockSize, greaterThan(0));
        await pool.echo();
        await expectLater(
          pool.stat(scratch.path('missing')),
          throwsType(Smb2ErrorType.notFound),
        );
        expect(await pool.exists(scratch.path('missing')), isFalse);
        expect(sameBytes(await read, bigData), isTrue);
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('a sync call serves the reads in flight', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        final read = pool.readFromHandle(h, length: big);
        final entries = await pool.listDirectory(scratch.dir);
        expect(entries.map((e) => e.name), contains('big.bin'));
        await pool.writeFile(scratch.path('small'), pattern(1000));
        expect(await pool.readFile(scratch.path('small')), pattern(1000));
        expect(sameBytes(await read, bigData), isTrue);
      } finally {
        await pool.closeHandle(h);
      }
    });

    test('a link opens and reads through', () async {
      final data = pattern(3000, 4);
      await pool.writeFile(scratch.path('ln_target'), data);
      await pool.symlink('ln_target', scratch.path('ln_link'));
      final link = scratch.path('ln_link');
      expect(sameBytes(await pool.readFile(link), data), isTrue);
      expect(
        sameBytes(
          await pool.readFileRange(link, offset: 10, length: 20),
          data.sublist(10, 30),
        ),
        isTrue,
      );
      final streamed = await pool.streamFile(link, start: 7).toList();
      expect(
        sameBytes([for (final c in streamed) ...c], data.sublist(7)),
        isTrue,
      );
      final (h, size) = await pool.openFileWithSize(link);
      try {
        expect(size, data.length);
        expect(await pool.readFromHandle(h, length: 5), data.sublist(0, 5));
      } finally {
        await pool.closeHandle(h);
      }
      expect(await worker.handleCount(), 0);
    }, skip: noSymlink);

    test('whole-file reads and ranges come back whole', () async {
      final reads = await Future.wait([
        pool.readFile(smallFile),
        pool.readFile(bigFile),
        for (var i = 0; i < 8; i++)
          pool.readFileRange(bigFile, offset: i * 100003, length: 70000),
      ]);
      expect(sameBytes(reads[0], smallData), isTrue);
      expect(sameBytes(reads[1], bigData), isTrue);
      for (var i = 0; i < 8; i++) {
        expect(
          sameBytes(
            reads[2 + i],
            bigData.sublist(i * 100003, i * 100003 + 70000),
          ),
          isTrue,
        );
      }
      expect(await worker.handleCount(), 0);
    });

    test('a walk on one worker yields what a sync one does', () async {
      final sync = await connectPool(workers: 1, pipelined: false);
      try {
        final expected = await sync
            .streamDirectory(tree, recursive: true)
            .map((e) => e.name)
            .toList();
        final got = await pool
            .streamDirectory(tree, recursive: true)
            .map((e) => e.name)
            .toList();
        expect(got, expected);
        expect(got, hasLength(2 * dirs));
      } finally {
        await sync.disconnect();
      }
    });

    test('a stat does not wait for a whole file, or a long range', () async {
      final name = scratch.path('large.bin');
      final data = pattern(40 * 1024 * 1024 + 77, 9);
      await pool.writeFile(name, data);
      for (final read in [
        () => pool.readFile(name),
        // More than one request carries, and past the end.
        () => pool.readFileRange(name, offset: 5, length: 50 * 1024 * 1024),
      ]) {
        var readDone = false;
        final reads = Future.wait([
          for (var i = 0; i < 4; i++) read(),
        ]).whenComplete(() => readDone = true);
        // The first request of each is back, and sub-reads of the rest are
        // out.
        while (!readDone && await worker.inFlight() <= 4) {}
        await pool.stat(name);
        expect(readDone, isFalse, reason: 'the stat waited for the reads');
        for (final bytes in await reads) {
          final from = data.length - bytes.length;
          expect(sameBytes(bytes, data.sublist(from)), isTrue);
        }
      }
      expect(await worker.inFlight(), 0);
      await pool.deleteFile(name);
    });

    test('a whole file whose replies come short comes back whole', () async {
      await worker.shortSubReadsNext(7);
      expect(sameBytes(await pool.readFile(bigFile), bigData), isTrue);
      await worker.shortSubReadsNext(7);
      final range = await pool.readFileRange(bigFile, offset: 9, length: big);
      expect(sameBytes(range, bigData.sublist(9)), isTrue);
    });

    test('a cancelled whole-file read stops its sub-reads', () async {
      for (final read in [
        (Smb2CancelToken t) => pool.readFile(bigFile, cancelToken: t),
        (Smb2CancelToken t) =>
            pool.readFileRange(bigFile, offset: 1, length: big, cancelToken: t),
      ]) {
        for (var ms = 0; ms < 12; ms += 2) {
          final token = Smb2CancelToken();
          final bytes = outcome(read(token));
          await Future<void>.delayed(Duration(milliseconds: ms));
          token.cancel();
          expect(await bytes, anyOf(isNull, cancelled));
          await eventually(() async => await worker.inFlight() == 0);
          expect(worker.load, 0);
        }
      }
      // No handle is left open on the file: it can be replaced.
      final other = scratch.path('cancelled.bin');
      await pool.copy(bigFile, other);
      final token = Smb2CancelToken();
      final read = outcome(pool.readFile(other, cancelToken: token));
      token.cancel();
      await read;
      await pool.deleteFile(other);
      expect(await pool.exists(other), isFalse);
    });

    for (final (what, read) in [
      (
        'a whole file',
        (Smb2Pool p, String name, Smb2CancelToken? t) {
          return p.readFile(name, cancelToken: t);
        },
      ),
      (
        'a long range',
        (Smb2Pool p, String name, Smb2CancelToken? t) {
          return p.readFileRange(name, length: 1 << 40, cancelToken: t);
        },
      ),
    ]) {
      test('a change sent behind the read of $what waits for it', () async {
        final name = scratch.path('changed $what.bin');
        for (var ms = 0; ms < 8; ms++) {
          await pool.writeFile(name, bigData);
          final bytes = read(pool, name, null);
          await Future<void>.delayed(Duration(milliseconds: ms));
          final change = switch (ms % 4) {
            0 => pool.writeFile(name, smallData),
            1 => pool.truncate(name, 1500000),
            2 => pool.rename(name, '$name.$ms'),
            _ => pool.deleteFile(name),
          };
          expect(sameBytes(await bytes, bigData), isTrue, reason: '$ms ms');
          await change;
        }
      });

      test('nor is one refused behind a cancelled read of $what', () async {
        final name = scratch.path('given_up.bin');
        for (var ms = 0; ms < 8; ms++) {
          await pool.writeFile(name, bigData);
          final token = Smb2CancelToken();
          final bytes = outcome(read(pool, name, token));
          await Future<void>.delayed(Duration(milliseconds: ms));
          token.cancel();
          await bytes;
          await pool.deleteFile(name);
        }
      });
    }

    test('one large file at a time is open, and in memory', () async {
      // Each of the others has the bytes of its first request at most.
      final before = _virtualKib();
      var most = 0, left = 40;
      final reads = [
        for (var i = 0; i < 40; i++)
          pool.readFile(bigFile).then((bytes) {
            left--;
            expect(bytes.length, big);
          }),
      ];
      while (left > 38) {
        most = max(most, _virtualKib() - before);
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await Future.wait(reads);
      expect(most, lessThan(200 * 1024));
    }, testOn: 'linux');

    test('a cancelled walk leaves nothing', () async {
      final token = Smb2CancelToken();
      final events = StreamIterator(
        pool.streamDirectory(tree, recursive: true, cancelToken: token),
      );
      // Into the directories, with the listings ahead sent.
      for (var i = 0; i < dirs + 1; i++) {
        expect(await events.moveNext(), isTrue);
      }
      token.cancel();
      await expectLater(() async {
        while (await events.moveNext()) {}
      }(), throwsType(Smb2ErrorType.cancelled));
      await events.cancel();
      await eventually(() async => worker.load == 0);
      expect(await worker.inFlight(), 0);
      expect(await worker.handleCount(), 0);
    });

    test('a stat does not wait for a whole read', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      try {
        var readDone = false;
        // Four whole reads, so the stat has more than a loopback's few
        // milliseconds to overtake them in.
        final read = Future.wait([
          for (var i = 0; i < 4; i++) pool.readFromHandle(h, length: big),
        ]).whenComplete(() => readDone = true);
        await eventually(() async => await worker.inFlight() > 0);
        await pool.stat(bigFile);
        expect(readDone, isFalse, reason: 'the stat waited for the read');
        await read;
      } finally {
        await pool.closeHandle(h);
      }
    });
  });

  /// How many workers of [pool] six calls one after the other go to: reads,
  /// or [call].
  Future<int> usedBy(Smb2Pool pool, [Future<void> Function()? call]) async {
    await poolJoined(pool);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    final since = Stopwatch()..start();
    for (var i = 0; i < 6; i++) {
      await (call?.call() ?? pool.readFileRange(bigFile, length: 100));
    }
    return poolWorkers(pool).where((w) => w.idleFor < since.elapsed).length;
  }

  test('calls one after the other stay on the connection used last', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    try {
      expect(await usedBy(pool), 1);
      // Not on the one that has a file open: its next read would wait.
      final (h, _) = await pool.openFileWithSize(bigFile);
      final holds = poolFiles(pool).indexOf(1);
      await pool.readFromHandle(h, length: 100);
      // Further apart than the clocks of the workers, or the read just made
      // passes for the stat.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final since = Stopwatch()..start();
      await pool.stat(bigFile);
      final used = poolWorkers(
        pool,
      ).indexWhere((w) => w.idleFor < since.elapsed);
      expect(used, isNot(holds));
      await pool.closeHandle(h);
      // Two at once still take two.
      expect(poolFiles(pool), everyElement(0));
      await Future.wait([pool.stat(bigFile), pool.stat(bigFile)]);
    } finally {
      await pool.disconnect();
    }
  });

  test('writes one after the other go around the workers', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    final path = scratch.path('around');
    final bytes = Uint8List(100);
    try {
      expect(await usedBy(pool, () => pool.writeFile(path, bytes)), 4);
      expect(
        await usedBy(pool, () => pool.streamWrite(path, Stream.value(bytes))),
        4,
      );
    } finally {
      await pool.disconnect();
    }
  });

  test('large files read one after the other go around the workers', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    try {
      expect(await usedBy(pool, () => pool.readFile(bigFile)), 4);
      expect(
        await usedBy(
          pool,
          () => pool.readFileRange(bigFile, length: 2 * 1024 * 1024),
        ),
        4,
      );
      // The small reads after them keep theirs, from the second on.
      await pool.readFileRange(bigFile, length: 100);
      expect(await usedBy(pool), 1);
    } finally {
      await pool.disconnect();
    }
  });

  // More than one request carries, on every server: a read that is one may
  // end before or after the change, as any two calls not awaited.
  for (final (what, read) in [
    ('readFile', (Smb2Pool p, String path) => p.readFile(path)),
    (
      'readFileRange',
      (Smb2Pool p, String path) => p.readFileRange(path, length: big),
    ),
  ]) {
    test('a handle changes a file once the $what before it is over', () async {
      final pool = await connectPool(workers: 1, pipelined: true);
      final path = scratch.path('behind_$what');
      final old = bigData;
      try {
        for (var i = 0; i < 6; i++) {
          await pool.writeFile(path, old);
          final handle = await pool.openFileWrite(path);
          final bytes = read(pool, path)..ignore();
          final change = i.isEven
              ? pool.ftruncateHandle(handle, 0)
              : handle.write(Uint8List(big));
          expect(await bytes, old);
          await change;
          await handle.close();
          expect(await pool.fileSize(path), i.isEven ? 0 : big);
        }
      } finally {
        await pool.disconnect();
      }
    });
  }

  test('a read after the listing of a large directory goes around', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    final folder = scratch.path('large');
    try {
      await pool.mkdir(folder);
      await Future.wait([
        for (var i = 0; i < 100; i++)
          pool.writeFile('$folder/$i', Uint8List(0)),
      ]);
      expect(await usedBy(pool, () => pool.listDirectory(folder)), 1);
      var turn = 0;
      Future<void> inTurn(String folder) => (turn++).isEven
          ? pool.listDirectory(folder)
          : pool.readFileRange(bigFile, length: 100);
      expect(await usedBy(pool, () => inTurn(folder)), greaterThan(1));
      // Behind a small one they stay.
      expect(await usedBy(pool, () => inTurn(tree)), 1);
    } finally {
      await pool.disconnect();
    }
  });

  test('files opened after a rest go around the workers', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    Future<void> rested(Future<void> Function() call) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await call();
    }

    try {
      Future<void> stream() => pool.streamFile(smallFile).drain<void>();
      Future<void> handle() =>
          pool.withFile(smallFile, (h) => h.read(length: 100));
      Future<void> read() => pool.readFileRange(bigFile, length: 100);
      expect(await usedBy(pool, () => rested(stream)), 4);
      expect(await usedBy(pool, () => rested(handle)), 4);
      expect(await usedBy(pool, () => rested(read)), 1);
      // One after the other they take the warm ones: the close of the file
      // before may still be on its way, and then it is another one's turn.
      expect(await usedBy(pool, stream), lessThan(4));
    } finally {
      await pool.disconnect();
    }
  });

  test('reads stay on their connection with writes between them', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    final path = scratch.path('between');
    try {
      await poolJoined(pool);
      final reads = <int>{}, writes = <int>{};
      // The worker each call went to: the one that has answered since.
      Future<int> workerOf(Future<void> Function() call) async {
        // Further apart than the steps of the Windows clock, or the workers
        // seem idle for as long as each other.
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final before = [for (final w in poolWorkers(pool)) w.answers];
        await call();
        final after = [for (final w in poolWorkers(pool)) w.answers];
        return [
          for (var i = 0; i < after.length; i++)
            if (after[i] != before[i]) i,
        ].single;
      }

      for (var i = 0; i < 8; i++) {
        reads.add(
          await workerOf(() => pool.readFileRange(bigFile, length: 100)),
        );
        writes.add(await workerOf(() => pool.writeFile(path, Uint8List(100))));
      }
      expect(reads, hasLength(1));
      // Around the others: that of the reads is never the one idle longest.
      expect(writes, hasLength(3));
      expect(writes, isNot(contains(reads.single)));
    } finally {
      await pool.disconnect();
    }
  });

  test('echoes go around the workers, as a keepalive has to', () async {
    final pool = await connectPool(workers: 4, pipelined: true);
    try {
      await poolJoined(pool);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final since = Stopwatch()..start();
      // Further than the clock of the workers, which on Windows moves by
      // steps, or the first echo passes for one before the start.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      for (var i = 0; i < 4; i++) {
        await pool.echo();
        await pool.stat(bigFile);
      }
      expect(
        poolWorkers(pool).where((w) => w.idleFor < since.elapsed),
        hasLength(4),
      );
    } finally {
      await pool.disconnect();
    }
  });

  test('the calls of a pool that is not go around its workers', () async {
    final pool = await connectPool(workers: 4, pipelined: false);
    try {
      expect(await usedBy(pool), 4);
    } finally {
      await pool.disconnect();
    }
  });

  test('the files of a slot are counted wherever they go', () async {
    final pool = await connectPool(pipelined: true);
    try {
      final (a, _) = await pool.openFileWithSize(bigFile);
      final (b, _) = await pool.openFileWithSize(bigFile);
      expect(poolFiles(pool), [1, 1]);
      // Its worker is lost and cannot come back: the file goes to the other.
      moveHandle(a, b);
      expect(poolFiles(pool)..sort(), [0, 2]);
      await pool.closeHandle(a);
      await pool.closeHandle(a);
      await pool.closeHandle(b);
      moveHandle(a, b);
      expect(poolFiles(pool), [0, 0]);
    } finally {
      await pool.disconnect();
    }
  });

  test('the workers share one window, that moves within its bounds', () async {
    final pool = await connectPool(pipelined: true);
    try {
      const kib = 1024;
      final [a, b] = poolWorkers(pool);
      // What any link starts with: nobody moves bytes, so a line that began
      // now would have it all, in two parts once the round trip is known to
      // be short.
      for (final w in [a, b]) {
        final room = (await w.readWindow())!;
        expect(room.window, 256 * kib);
        expect(room.subRead, anyOf(32 * kib, 128 * kib));
      }
      await Future.wait([
        for (var i = 0; i < 8; i++) pool.streamFile(bigFile).forEach((_) {}),
      ]);
      // Where it settles is the loopback's to say.
      final (x, y) = ((await a.readWindow())!, (await b.readWindow())!);
      for (final room in [x, y]) {
        expect(room.window, inInclusiveRange(32 * kib, 16 * 1024 * kib));
        expect(room.subRead, inInclusiveRange(16 * kib, 512 * kib));
      }
      expect(x.window, isNot(256 * kib));
      expect(x, y);
    } finally {
      await pool.disconnect();
    }
  });

  test('a stat waits for a whole read on a worker that is not', () async {
    final pool = await connectPool(workers: 1, pipelined: false);
    try {
      final (h, _) = await pool.openFileWithSize(bigFile);
      var readDone = false;
      final read = pool
          .readFromHandle(h, length: big)
          .whenComplete(() => readDone = true);
      await pool.stat(bigFile);
      expect(readDone, isTrue);
      await read;
      await pool.closeHandle(h);
    } finally {
      await pool.disconnect();
    }
  });

  // The server's replies held back by a proxy: what the worker keeps in
  // flight shows, and a worker blocked in a sync call does not answer.
  group('a pipelined worker whose replies are held', () {
    late TcpProxy proxy;
    late Smb2Pool pool;
    late Worker w;
    setUp(() async {
      proxy = await TcpProxy.start();
      pool = await connectPool(workers: 1, host: proxy.host, pipelined: true);
      w = worker(pool);
      // The echoes that measure the round trip as the worker starts are
      // back: what is in flight is the test's.
      await eventually(() async => await w.inFlight() == 0);
    });
    tearDown(() async {
      proxy.releaseReplies();
      await pool.disconnect();
      await proxy.close();
    });

    /// The requests [w] has in flight; a worker blocked in a sync call,
    /// which waits for the replies held, fails it.
    Future<int> inFlight() => w.inFlight().timeout(
      const Duration(seconds: 2),
      onTimeout: () => fail('the worker is blocked in a sync call'),
    );

    test('a listing does not hold the worker', () async {
      proxy.holdReplies();
      final listing = pool.listDirectory(scratch.dir);
      await eventually(() async => await inFlight() >= 1);
      // A stat goes out beside it.
      final stat = pool.stat(bigFile);
      await eventually(() async => await inFlight() >= 2);
      proxy.releaseReplies();
      expect((await listing).map((e) => e.name), contains('big.bin'));
      expect((await stat).size, big);
    });

    test('listings past the cap wait their turn', () async {
      proxy.holdReplies();
      final listings = [
        for (var i = 0; i < pipelineMaxOps + 8; i++)
          pool.listDirectory(scratch.dir),
      ];
      await eventually(() async => await inFlight() >= pipelineMaxOps);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await inFlight(), pipelineMaxOps);
      proxy.releaseReplies();
      for (final l in await Future.wait(listings)) {
        expect(l.map((e) => e.name), contains('big.bin'));
      }
      await eventually(() async => await inFlight() == 0);
    });

    test('a call that cannot be queued fails, and leaves its place', () async {
      final tmp = Directory.systemTemp.createTempSync('dart_smb2_bad');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final local = File('${tmp.path}/up')..writeAsBytesSync(smallData);
      // The worker refuses the name as it makes the request.
      final bad = scratch.path('a\u0000b');
      final calls = <Future<Object?> Function()>[
        () => pool.stat(bad),
        () => pool.statvfs(bad),
        () => pool.listDirectory(bad),
        () => pool.openFile(bad),
        () => pool.openFileWithSize(bad),
        () => pool.streamFile(bad).drain<void>(),
        () => pool.readFile(bad),
        () => pool.readFileRange(bad, length: 10),
        () => pool.uploadFile(local.path, bad),
      ];
      final refused = throwsType(Smb2ErrorType.invalidParam);
      for (final call in calls) {
        await expectLater(call(), refused);
        expect(await inFlight(), 0);
      }
      // The same when each waits its turn, with one behind that is fine.
      proxy.holdReplies();
      final listings = [
        for (var i = 0; i < pipelineMaxOps; i++)
          pool.listDirectory(scratch.dir),
      ];
      await eventually(() async => await inFlight() >= pipelineMaxOps);
      final waited = [for (final call in calls) expectLater(call(), refused)];
      final good = pool.stat(smallFile);
      proxy.releaseReplies();
      await Future.wait(listings);
      await Future.wait(waited);
      expect((await good).size, smallData.length);
      await eventually(() async => await inFlight() == 0);
      expect(proxy.forwarded, 1);
    });

    test('a change to a path keeps its order past the cap', () async {
      final dir = scratch.path('after_the_cap');
      proxy.holdReplies();
      final listings = [
        for (var i = 0; i < pipelineMaxOps; i++)
          pool.listDirectory(scratch.dir),
      ];
      await eventually(() async => await inFlight() >= pipelineMaxOps);
      // Waits its turn, and the mkdir behind it: the directory is not there.
      final before = pool.exists(dir);
      final made = pool.mkdir(dir);
      final after = pool.exists(dir);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      proxy.releaseReplies();
      expect(await before, isFalse);
      await made;
      expect(await after, isTrue);
      await Future.wait(listings);
    });

    test('a file of two requests takes no third one', () async {
      final path = scratch.path('two_requests');
      await pool.writeFile(path, pattern(1500000, 3));
      var requests = 0;
      proxy.onRequest = (data) {
        // Not the echoes that time the link.
        if (data.length > 16 && data[16] != 13) requests++;
      };
      final bytes = await pool.readFile(path);
      proxy.onRequest = null;
      expect(sameBytes(bytes, pattern(1500000, 3)), isTrue);
      expect(requests, 2);
    });

    test('a cancelled change that waited its turn is not made', () async {
      final read = scratch.path('held_read'), kept = scratch.path('kept');
      final made = scratch.path('made');
      await pool.writeFile(read, bigData);
      await pool.writeFile(kept, smallData);
      for (final (what, change) in [
        (
          'delete',
          (Smb2CancelToken t) => pool.deleteFile(read, cancelToken: t),
        ),
        (
          'rename',
          (Smb2CancelToken t) => pool.rename(kept, made, cancelToken: t),
        ),
        ('mkdir', (Smb2CancelToken t) => pool.mkdir(made, cancelToken: t)),
        (
          'truncate',
          (Smb2CancelToken t) => pool.truncate(kept, 1, cancelToken: t),
        ),
      ]) {
        proxy.holdReplies();
        final bytes = pool.readFile(read);
        await eventually(() async => await inFlight() >= 1);
        // The first waits for the read, the second for the first.
        final times = pool.setFileTimes(read, modified: DateTime(2020));
        final token = Smb2CancelToken();
        final cancelled = outcome(change(token));
        await inFlight();
        token.cancel();
        expect(
          await cancelled,
          isA<Smb2Exception>().having((e) => e.isCancelled, 'cancelled', true),
        );
        proxy.releaseReplies();
        expect((await bytes).length, bigData.length);
        await times;
        await pool.echo();
        expect(await pool.exists(read), isTrue, reason: what);
        expect(await pool.exists(made), isFalse, reason: what);
        expect((await pool.stat(kept)).size, smallData.length, reason: what);
      }
    });

    test('nor when another call comes before the cancellation', () async {
      final path = scratch.path('not_deleted');
      await pool.writeFile(path, pattern(100000, 1));
      proxy.holdReplies();
      final bytes = pool.readFile(path);
      await eventually(() async => await inFlight() >= 1);
      final token = Smb2CancelToken();
      final cancelled = outcome(pool.deleteFile(path, cancelToken: token));
      await inFlight();
      // The worker serves the readlink, sync, before it reads that the
      // delete was cancelled, and the read ends meanwhile.
      poolWorkers(pool).single.busy(100);
      final other = outcome(pool.readlink(bigFile));
      token.cancel();
      await cancelled;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      proxy.releaseReplies();
      await (bytes, other).wait;
      await pool.echo();
      expect(await pool.exists(path), isTrue);
    });

    // A whole-file write of several requests runs in one sync call, which
    // looks for its own cancellation between two of them. This one was held
    // behind a write to the same path.
    for (final (what, cancelled) in [
      ('of another call does not cut it short', false),
      ('of its own stops it', true),
    ]) {
      test('a write that waited its turn: a cancellation $what', () async {
        final path = scratch.path('held_write_$cancelled');
        const length = 64 * 1024 * 1024;
        final h = await pool.openFileWrite(path, truncate: true);
        proxy.holdReplies();
        final first = pool.writeToHandle(h, pattern(1000, 1));
        final write = Smb2CancelToken();
        final whole = outcome(
          pool.writeFile(path, pattern(length, 7), cancelToken: write),
        );
        await eventually(() async => await inFlight() >= 1);
        // The last call the worker takes before it runs the write. It waits
        // behind the write, so nothing tells when the worker has it, and any
        // other call would take its place as the last: hence the delay.
        final read = Smb2CancelToken();
        final other = outcome(pool.readFile(path, cancelToken: read));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final sent = proxy.sentBytes;
        // Halfway, the replies stop: the write cannot end before the worker
        // has the cancellation.
        final halfway = Completer<void>();
        proxy.onRequest = (_) {
          if (halfway.isCompleted ||
              proxy.sentBytes <= sent + 8 * 1024 * 1024) {
            return;
          }
          proxy.holdReplies();
          halfway.complete();
        };
        proxy.releaseReplies();
        await halfway.future;
        (cancelled ? write : read).cancel();
        await pumpEventQueue();
        proxy.releaseReplies();
        await first;
        if (cancelled) {
          expect(
            await whole,
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.cancelled,
            ),
          );
          await other;
          expect(proxy.sentBytes - sent, lessThan(length));
        } else {
          expect(await whole, isNull);
          expect(await other, isA<Smb2Exception>());
          expect((await pool.stat(path)).size, length);
        }
        await pool.closeHandle(h);
      });
    }

    test('a dropped line frees the reads that waited for the window', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      // One read fills the window; the buffers of the others, 12 MiB each,
      // are allocated and nothing of them is sent.
      Future<void> round() async {
        proxy.holdReplies();
        final reads = [
          for (var i = 0; i < 4; i++) pool.readFromHandle(h, length: big),
        ];
        await eventually(() async => await worker(pool).inFlight() > 0);
        proxy.drop();
        await Future.wait(reads);
      }

      await round();
      final before = _virtualKib();
      for (var i = 0; i < 10; i++) {
        await round();
      }
      // 36 MiB leaked per round would be 360.
      expect(_virtualKib() - before, lessThan(200 * 1024));
      await pool.closeHandle(h);
    }, testOn: 'linux');

    test('a write is split and kept in flight', () async {
      final path = scratch.path('split_write');
      final h = await pool.openFileWrite(path, truncate: true);
      proxy.holdReplies();
      final write = pool.writeToHandle(h, bigData);
      await eventually(() async => await inFlight() >= 2);
      // A stat goes out beside it.
      final before = await inFlight();
      final stat = pool.stat(smallFile);
      await eventually(() async => await inFlight() > before);
      proxy.releaseReplies();
      await write;
      expect((await stat).size, smallData.length);
      await pool.closeHandle(h);
      expect(sameBytes(await pool.readFile(path), bigData), isTrue);
    });

    test('short writes are sent again for the rest', () async {
      final path = scratch.path('short_write');
      final h = await pool.openFileWrite(path, truncate: true);
      await w.shortSubReadsNext(9);
      await pool.writeToHandle(h, bigData);
      await pool.closeHandle(h);
      expect(sameBytes(await pool.readFile(path), bigData), isTrue);
    });

    test('calls after a write not awaited see it done', () async {
      final path = scratch.path('Ordered');
      final moved = scratch.path('ordered_moved');
      final h = await pool.openFileWrite(path, truncate: true);
      proxy.holdReplies();
      final write = pool.writeToHandle(h, bigData);
      await eventually(() async => await inFlight() >= 1);
      // The path is the same for the server, whatever its case.
      final stat = pool.stat(path.toLowerCase());
      final listing = pool.listDirectory(scratch.dir);
      final whole = pool.readFile(path);
      final times = pool.setFileTimes(path, modified: DateTime.utc(2001));
      final after = pool.stat(path);
      final other = pool.stat(smallFile);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      proxy.releaseReplies();
      expect((await stat).size, big);
      final listed = (await listing).firstWhere((e) => e.name == 'Ordered');
      // NTFS puts the size in the directory once the file is closed.
      if (server.kind != ServerKind.windows) expect(listed.size, big);
      expect(sameBytes(await whole, bigData), isTrue);
      await write;
      await times;
      expect((await after).size, big);
      expect((await other).size, smallData.length);
      await pool.closeHandle(h);
      await pool.rename(path, moved);
      expect(await pool.fileSize(moved), big);
      final closed = await pool.listDirectory(scratch.dir);
      expect(closed.firstWhere((e) => e.name == 'ordered_moved').size, big);
    });

    test('writes, a truncation and a close of a handle keep order', () async {
      final path = scratch.path('handle_order');
      final h = await pool.openFileWrite(path, truncate: true);
      proxy.holdReplies();
      final calls = [
        pool.writeToHandle(h, bigData),
        // Over the first one, which it must not come before.
        pool.writeToHandle(h, pattern(2000000, 9), offset: 11000000),
        pool.ftruncateHandle(h, 12000000),
        pool.writeToHandle(h, pattern(100, 5), offset: 12000000),
        pool.fsyncHandle(h),
        pool.closeHandle(h),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 100));
      proxy.releaseReplies();
      await Future.wait(calls);
      final expected = BytesBuilder()
        ..add(bigData.sublist(0, 11000000))
        ..add(pattern(2000000, 9).sublist(0, 1000000))
        ..add(pattern(100, 5));
      expect(
        sameBytes(await pool.readFile(path), expected.takeBytes()),
        isTrue,
      );
      expect(await w.handleCount(), 0);
    });

    test('a cancelled write keeps its buffer until it is back', () async {
      final h = await pool.openFileWrite(
        scratch.path('cancelled_write'),
        truncate: true,
      );
      final token = Smb2CancelToken();
      proxy.holdReplies();
      final write = pool.writeToHandle(h, bigData, cancelToken: token);
      await eventually(() async => await inFlight() >= 1);
      token.cancel();
      await expectLater(write, throwsType(Smb2ErrorType.cancelled));
      // libsmb2 may still send from it.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(w.debugHeldBuffers, 1);
      proxy.releaseReplies();
      await eventually(() => w.debugHeldBuffers == 0);
      // The connection goes on.
      await pool.writeToHandle(h, smallData);
      await pool.closeHandle(h);
      expect(proxy.forwarded, 1);
    });

    test('an upload whose line drops ends with the whole file', () async {
      final path = scratch.path('dropped_upload');
      var chunks = 0;
      await pool.streamWrite(
        path,
        Stream.fromIterable([
          for (var i = 0; i < big; i += 1 << 20)
            bigData.sublist(i, i + (1 << 20) > big ? big : i + (1 << 20)),
        ]).map((c) {
          if (++chunks == 4 || chunks == 9) proxy.drop();
          return c;
        }),
      );
      expect(proxy.forwarded, greaterThan(1));
      expect(sameBytes(await pool.readFile(path), bigData), isTrue);
      await eventually(() => poolWorkers(pool).single.debugHeldBuffers == 0);
    });

    test('a walk lists ahead on one pipelined worker', () async {
      final events = StreamIterator(
        pool.streamDirectory(tree, recursive: true),
      );
      final names = <String>[];
      // The directories of the root, all of them in its one listing.
      while (names.length < dirs) {
        expect(await events.moveNext(), isTrue);
        names.add(events.current.name);
      }
      proxy.holdReplies();
      // On into the first directory: it is listed, and those after it too.
      final next = events.moveNext();
      await eventually(() async => await inFlight() >= 2);
      proxy.releaseReplies();
      if (await next) names.add(events.current.name);
      while (await events.moveNext()) {
        names.add(events.current.name);
      }
      expect(names, hasLength(2 * dirs));
      expect(names.toSet(), {
        for (var i = 0; i < dirs; i++) ...['d$i', 'd$i/f'],
      });
    });

    test('a walk cancelled with listings in flight leaves nothing', () async {
      final token = Smb2CancelToken();
      final events = StreamIterator(
        pool.streamDirectory(tree, recursive: true, cancelToken: token),
      );
      for (var i = 0; i < dirs; i++) {
        expect(await events.moveNext(), isTrue);
      }
      proxy.holdReplies();
      final next = events.moveNext();
      await eventually(() async => await inFlight() >= 2);
      token.cancel();
      await expectLater(next, throwsType(Smb2ErrorType.cancelled));
      proxy.releaseReplies();
      await events.cancel();
      await eventually(() async => w.load == 0 && await inFlight() == 0);
      expect(await w.handleCount(), 0);
    });

    test('two small reads are in flight together', () async {
      proxy.holdReplies();
      final reads = [
        pool.readFileRange(bigFile, offset: 11, length: 1000),
        pool.readFileRange(bigFile, offset: 50000, length: 3000),
      ];
      await eventually(() async => await inFlight() >= 2);
      proxy.releaseReplies();
      final got = await Future.wait(reads);
      expect(got[0], bigData.sublist(11, 1011));
      expect(got[1], bigData.sublist(50000, 53000));
    });

    test(
      'opens, a stream start and whole-file reads go out together',
      () async {
        proxy.holdReplies();
        final opened = pool.openFileWithSize(bigFile);
        final whole = pool.readFile(smallFile);
        // Its first chunk is what the open brings.
        final first = pool.streamFile(bigFile).first;
        await eventually(() async => await inFlight() >= 3);
        proxy.releaseReplies();
        final (h, size) = await opened;
        expect(size, big);
        expect(
          await pool.readFromHandle(h, length: 10),
          bigData.sublist(0, 10),
        );
        await pool.closeHandle(h);
        expect(sameBytes(await whole, smallData), isTrue);
        expect(sameBytes(await first, bigData.sublist(0, 128 << 10)), isTrue);
        await eventually(() async => await w.handleCount() == 0);
      },
    );

    test('an abandoned async open closes its file', () async {
      final path = scratch.path('abandoned');
      await pool.writeFile(path, pattern(100));
      proxy.holdReplies();
      final token = Smb2CancelToken();
      final open = pool.openFile(path, cancelToken: token);
      await eventually(() async => await inFlight() >= 1);
      token.cancel();
      await expectLater(open, throwsType(Smb2ErrorType.cancelled));
      proxy.releaseReplies();
      await eventually(() async => w.load == 0 && await w.handleCount() == 0);
      await eventually(() async => await openCountOn(path) == 0);
    }, tags: 'samba-only');

    test('a read sent after its close fails as closed', () async {
      final h = await pool.openFile(bigFile);
      final id = handleIdOf(h);
      proxy.holdReplies();
      final first = w.call(ReadHandle(id, 0, 1000));
      await eventually(() async => await inFlight() >= 1);
      // The close waits for the read before it; the read after it fails,
      // as on a sync worker, where the close has run by then.
      final closed = w.call(CloseHandle(id));
      await expectLater(
        w.call(ReadHandle(id, 0, 1000)),
        throwsType(Smb2ErrorType.state),
      );
      proxy.releaseReplies();
      expect(await first, bigData.sublist(0, 1000));
      await closed;
      expect(await w.handleCount(), 0);
      // The pool's own close finds the file closed.
      await pool.closeHandle(h);
    });

    test('a flush waits for the reads before it', () async {
      final h = await pool.openFile(bigFile);
      try {
        proxy.holdReplies();
        final read = pool.readFromHandle(h, length: 1000);
        await eventually(() async => await inFlight() >= 1);
        final before = await inFlight();
        // Sync, it would block the worker until the replies come; it waits
        // instead, unsent, behind the read.
        final flush = pool
            .fsyncHandle(h)
            .then<Object?>((_) => null, onError: (Object e) => e);
        expect(await inFlight(), before);
        proxy.releaseReplies();
        expect(await read, bigData.sublist(0, 1000));
        // Whatever the server makes of a flush of a file open for reading.
        final outcome = await flush;
        if (outcome is Smb2Exception) {
          expect(outcome.isNetworkFailure, isFalse, reason: '$outcome');
        }
      } finally {
        await pool.closeHandle(h);
      }
      expect(await w.handleCount(), 0);
    });
  });

  group('a pipelined worker whose connection drops', () {
    late TcpProxy proxy;
    late Smb2Pool pool;
    late int alive;
    setUp(() async {
      alive = Worker.debugAlive;
      proxy = await TcpProxy.start();
      pool = await connectPool(
        workers: 1,
        host: proxy.host,
        pipelined: true,
        timeout: const Duration(seconds: 5),
      );
    });
    tearDown(() async {
      await pool.disconnect();
      await proxy.close();
      await eventually(() => Worker.debugAlive == alive);
    });

    test('fails or repeats what was in flight, and reconnects', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      final calls = <Future<Object?>>[
        for (var i = 0; i < 4; i++)
          pool.readFromHandle(h, offset: i * 3000000, length: 3000000),
        for (var i = 0; i < 8; i++) pool.stat(bigFile),
        pool.statvfs(''),
        pool.echo(),
      ];
      // Held on the way, then cut: requests are in flight when it drops.
      await eventually(() async => await worker(pool).inFlight() > 0);
      proxy
        ..freeze()
        ..drop();
      final outcomes = await Future.wait([
        for (final c in calls)
          c.then<Object?>((v) => v, onError: (Object e) => e),
      ]).timeout(const Duration(seconds: 30));
      for (final o in outcomes) {
        if (o is Smb2Exception) {
          expect(o.isNetworkFailure, isTrue, reason: '$o');
        } else {
          expect(
            o,
            anyOf(
              isA<Uint8List>(),
              isA<Smb2Stat>(),
              isA<Smb2StatVfs>(),
              isNull,
            ),
            reason: 'neither a result nor a network failure',
          );
        }
      }
      // A fresh call reaches the server over a new connection.
      expect((await pool.stat(bigFile)).size, big);
      final again = await pool.readFile(scratch.path('big.bin'));
      expect(sameBytes(again, bigData), isTrue);
      expect(proxy.forwarded, greaterThan(1));
    });

    test('a pool disconnect with reads in flight ends cleanly', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      final reads = [
        for (var i = 0; i < 4; i++)
          pool.readFromHandle(h, offset: i * 3000000, length: 3000000)
            ..ignore(),
      ];
      await eventually(() async => await worker(pool).inFlight() > 0);
      await pool.disconnect();
      for (final r in reads) {
        await r.then<void>((_) {}, onError: (Object _) {});
      }
    });

    test('a frozen connection times the reads out', () async {
      final (h, _) = await pool.openFileWithSize(bigFile);
      proxy.freeze();
      final outcome = await pool
          .readFromHandle(h, length: big)
          .then<Object?>((v) => v, onError: (Object e) => e)
          .timeout(const Duration(seconds: 60));
      proxy.thaw();
      // The read fails with the timeout, or the pool repeats it on a new
      // connection, which reopens the file.
      if (outcome is Smb2Exception) {
        expect(outcome.isNetworkFailure, isTrue, reason: '$outcome');
      } else {
        expect(sameBytes(outcome! as Uint8List, bigData), isTrue);
      }
      expect((await pool.stat(bigFile)).size, big);
    }, timeout: const Timeout(Duration(seconds: 90)));
  });
}
