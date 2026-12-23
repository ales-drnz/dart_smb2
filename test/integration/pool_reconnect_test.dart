// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The pool against connections that drop: the calls it repeats, the order it
/// keeps, refused logins, workers that do not come back, and the races around
/// reconnects and native buffers.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import '_fixture.dart';

/// A write request's native buffer of [n] bytes, as the pool makes one.
int nativeBuffer(int n) => malloc<Uint8>(n).address;

void main() {
  final scratch = Scratch('reconnect');
  late TcpProxy proxy;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

  group('a dropped connection', () {
    late Smb2Pool pool;
    setUp(() async => pool = await connectPool(workers: 1, host: proxy.host));
    tearDown(() => pool.disconnect());

    test('is reconnected and the call repeated', () async {
      proxy.drop();
      expect((await pool.stat(seedFile)).size, seedSize);
      expect(proxy.forwarded, 2);
    });

    test('keeps a read handle usable', () async {
      final handle = await pool.openFile(seedFile);
      proxy.drop();
      final data = await pool.readFromHandle(handle, length: 16);
      expect(data.length, 16);
      await pool.closeHandle(handle);
    });

    test('is looked at for mkdir, which then succeeds', () async {
      final dir = scratch.path('dropped_mkdir');
      proxy.drop();
      await pool.mkdir(dir);
      expect((await pool.stat(dir)).isDirectory, isTrue);
    });

    test('mid-stream still delivers the whole file', () async {
      var chunks = 0;
      final bytes = await pool
          .streamFile(seedFile, chunkSize: 64 * 1024)
          .map((c) {
            if (++chunks == 2) proxy.drop();
            return c.length;
          })
          .fold<int>(0, (a, b) => a + b);
      expect(bytes, seedSize);
    });

    test('repeats a write with the bytes it was given', () async {
      final file = scratch.path('repeated.bin');
      final range = scratch.path('repeated_range.bin');
      final byHandle = scratch.path('repeated_handle.bin');
      final given = Uint8List(4096)..fillRange(0, 4096, 1);
      Future<void> check(
        String path,
        Future<void> Function(Uint8List data) write,
      ) async {
        final data = Uint8List.fromList(given);
        proxy.holdReplies();
        final sent = proxy.sentBytes;
        final written = write(data);
        await eventually(() => proxy.sentBytes > sent);
        // The caller reuses its buffer, then the line drops: the repeat.
        data.fillRange(0, data.length, 2);
        proxy.drop();
        await written;
        expect(await pool.readFile(path), given);
      }

      await check(file, (data) => pool.writeFile(file, data));
      await check(range, (data) => pool.writeFileRange(range, data));
      final handle = await pool.openFileWrite(byHandle, truncate: true);
      await check(byHandle, (data) => pool.writeToHandle(handle, data));
      await pool.closeHandle(handle);
    });
  });

  group('calls on one handle keep their order', () {
    Uint8List bytes(int length, int value) =>
        Uint8List(length)..fillRange(0, length, value);

    Future<(Smb2Pool, Smb2PoolHandle, String)> open({
      Duration timeout = const Duration(seconds: 20),
    }) async {
      final p = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: timeout,
      );
      final file = scratch.path('order_${Random().nextInt(1 << 30)}.bin');
      return (p, await p.openFileWrite(file, truncate: true), file);
    }

    for (final second in ['write', 'truncation']) {
      test('one made while a $second before it is still failing', () async {
        for (var i = 0; i < 4; i++) {
          final (p, handle, file) = await open();
          try {
            proxy.holdReplies();
            final calls = <Future<void>>[
              for (var j = 0; j < 8; j++)
                handle.write(bytes(1 << 20, 1), offset: j << 20),
              second == 'write'
                  ? handle.write(bytes(8 << 20, 1))
                  : p.ftruncateHandle(handle, 5),
            ];
            await Future<void>.delayed(const Duration(milliseconds: 30));
            proxy.drop();
            // The first failure is in, and the pool reconnects.
            while (poolWorkers(p).single.isUsable) {
              await Future<void>.delayed(Duration.zero);
            }
            calls.add(handle.write(bytes(8 << 20, 2)));
            await Future.wait(calls);
            await handle.close();
            final got = await p.readFile(file);
            expect(got.length, 8 << 20);
            expect(got.every((b) => b == 2), isTrue);
          } finally {
            await p.disconnect();
          }
        }
      });
    }

    test('with a cancel token and without, across a drop', () async {
      final (p, handle, file) = await open();
      try {
        proxy.holdReplies();
        final calls = [
          handle.write(bytes(100, 1), cancelToken: Smb2CancelToken()),
          handle.write(bytes(100, 2)),
          p.ftruncateHandle(handle, 10, cancelToken: Smb2CancelToken()),
        ];
        await Future<void>.delayed(const Duration(milliseconds: 50));
        proxy.drop();
        await Future.wait(calls);
        await handle.close();
        expect(await p.readFile(file), bytes(10, 2));
      } finally {
        await p.disconnect();
      }
    });

    test('when the first times out and the line then answers', () async {
      final (p, handle, file) = await open(timeout: const Duration(seconds: 2));
      try {
        proxy.holdReplies();
        final calls = [
          handle.write(bytes(100, 1)),
          handle.write(bytes(100, 2)),
        ];
        await Future<void>.delayed(const Duration(milliseconds: 3500));
        proxy.releaseReplies();
        await Future.wait(calls);
        await handle.close();
        expect(await p.readFile(file), bytes(100, 2));
      } finally {
        await p.disconnect();
      }
    });
  });

  test(
    'checkConnections tries again after a reconnect begun offline',
    () async {
      final p = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 2,
        connectTimeout: const Duration(seconds: 3),
        idleCheck: Duration.zero,
        pipelined: pipelinedRun,
      );
      try {
        proxy
          ..mode = ProxyMode.blackhole
          ..drop();
        final call = p.stat(seedFile).then<void>((_) {}, onError: (_) {});
        await Future<void>.delayed(const Duration(milliseconds: 500));
        // The network is back, but the connects under way will not know.
        proxy.mode = ProxyMode.forward;
        expect(await p.checkConnections(), isTrue);
        await call;
      } finally {
        await p.disconnect();
      }
    },
  );

  test('a reconnect that fails reaches a caller in an error zone', () async {
    final errors = <Object>[];
    final outcome = Completer<Object>();
    late Smb2Pool p;
    await runZonedGuarded(() async {
      p = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 10),
        connectTimeout: const Duration(seconds: 2),
        idleCheck: Duration.zero,
      );
    }, (e, _) => errors.add(e));
    try {
      proxy.holdReplies();
      final token = Smb2CancelToken();
      final cancelled = p.deleteFile('zz_none', cancelToken: token);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      token.cancel();
      await expectLater(cancelled, throwsA(isA<Smb2Exception>()));
      proxy
        ..mode = ProxyMode.blackhole
        ..drop();
      // The reconnect starts by itself, outside any caller's zone.
      await eventually(() => !poolWorkers(p).single.isUsable);
      runZonedGuarded(() {
        unawaited(
          p.stat(seedFile).then(outcome.complete, onError: outcome.complete),
        );
      }, (e, _) => errors.add(e));
      expect(
        await outcome.future.timeout(const Duration(seconds: 12)),
        isA<Smb2Exception>(),
      );
      expect(errors, isEmpty);
    } finally {
      proxy.mode = ProxyMode.forward;
      await p.disconnect();
    }
  });

  group('a refused login', () {
    setUp(() {
      Smb2Pool.debugRefusedRetry = const Duration(seconds: 2);
      addTearDown(() {
        Smb2Pool.debugRefusedRetry = const Duration(minutes: 5);
        Worker.debugConnectFailure = null;
      });
    });

    Future<Smb2Pool> refused(int workers) async {
      final p = await connectPool(workers: workers);
      Worker.debugConnectFailure = const Smb2Exception(
        'refused',
        type: Smb2ErrorType.auth,
      );
      final all = poolWorkers(p);
      final spawns = Worker.debugSpawns;
      for (final w in all) {
        w.crash();
      }
      await eventually(() => all.every((w) => w.isDead));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(Worker.debugSpawns - spawns, 1, reason: 'one bad login');
      return p;
    }

    test('is tried once for all the workers, at each interval', () async {
      final p = await refused(5);
      try {
        final spawns = Worker.debugSpawns;
        await eventually(() => Worker.debugSpawns > spawns);
        final calls = [
          for (var i = 0; i < 10; i++)
            expectLater(p.stat(seedFile), throwsA(isA<Smb2Exception>())),
        ];
        await Future.wait(calls);
        expect(Worker.debugSpawns - spawns, 1);
        Worker.debugConnectFailure = null;
        await eventually(() => poolWorkers(p).every((w) => w.isUsable));
      } finally {
        await p.disconnect();
      }
    });

    test('that then fails on the network leaves no worker down', () async {
      final p = await refused(3);
      try {
        Worker.debugConnectFailure = const Smb2Exception(
          'unreachable',
          type: Smb2ErrorType.connection,
        );
        final spawns = Worker.debugSpawns;
        await eventually(() => Worker.debugSpawns > spawns);
        Worker.debugConnectFailure = null;
        await eventually(() => poolWorkers(p).every((w) => w.isUsable));
      } finally {
        await p.disconnect();
      }
    });
  });

  group('reconnect', () {
    test('a call made during a reconnect waits for it', () async {
      final pool = await connectPool(workers: 1);
      try {
        final old = poolWorkers(pool).single;
        await old.failNext(1);
        final failing = pool.stat(seedFile);
        // Right as the old worker dies, while the new one connects.
        await eventually(
          () => old.isDead,
          poll: const Duration(milliseconds: 1),
        );
        expect(identical(poolWorkers(pool).single, old), isTrue);
        final waiting = pool.stat(seedFile);
        final dir = scratch.path('made_during_reconnect');
        final making = pool.mkdir(dir);
        expect((await failing).size, seedSize);
        expect((await waiting).size, seedSize);
        await making;
        expect(await pool.exists(dir), isTrue);
        expect(identical(poolWorkers(pool).single, old), isFalse);
      } finally {
        await pool.disconnect();
      }
    });

    test(
      'a failure seen after the reconnect does not replace the new worker',
      () async {
        final pool = await connectPool(workers: 1);
        try {
          final old = poolWorkers(pool).single;
          // A hangs on the old worker; B fails and replaces it. A then fails
          // when the old worker is killed, and is repeated on the new one.
          await old.hangNext();
          final a = pool.stat(seedFile);
          await old.failNext(1);
          await pool.stat(seedFile);
          final fresh = poolWorkers(pool).single;
          expect(identical(fresh, old), isFalse);
          expect((await a).size, seedSize);
          expect(identical(poolWorkers(pool).single, fresh), isTrue);
        } finally {
          await pool.disconnect();
        }
      },
    );
  });

  group('a slot that cannot reconnect', () {
    test('hands its calls to the other workers, and recovers', () async {
      final pool = await connectPool(host: proxy.host);
      try {
        proxy
          ..drop(0)
          ..mode = ProxyMode.refuse;
        for (var i = 0; i < 10; i++) {
          expect((await pool.stat(seedFile)).size, seedSize);
        }
        // The failed slot keeps retrying in the background.
        proxy.mode = ProxyMode.forward;
        await eventually(
          () => poolWorkers(pool).every((w) => w.isUsable),
          limit: const Duration(seconds: 20),
        );
      } finally {
        await pool.disconnect();
      }
    });

    test('fails a mkdir it cannot look at after one connect', () async {
      const connect = Duration(seconds: 2);
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        connectTimeout: connect,
      );
      try {
        proxy
          ..mode = ProxyMode.blackhole
          ..drop();
        final clock = Stopwatch()..start();
        await expectLater(
          pool.mkdir(scratch.path('dead_mkdir')),
          throwsA(
            isA<Smb2Exception>().having((e) => e.isNetworkFailure, 'net', true),
          ),
        );
        // The reconnect that failed is the only one: no worker is left to
        // look at the share with, so the call does not try another.
        expect(clock.elapsed, lessThan(connect * 1.75));
      } finally {
        proxy.mode = ProxyMode.forward;
        await pool.disconnect();
      }
    });

    test('does not hold up disconnect while it connects', () async {
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 10),
      );
      final spawns = Worker.debugSpawns;
      proxy
        ..mode = ProxyMode.blackhole
        ..drop();
      final call = pool.stat(seedFile)..ignore();
      await eventually(() => poolWorkers(pool).single.isDead);
      // The reconnect has started, into the black hole.
      await eventually(() => Worker.debugSpawns > spawns);
      final watch = Stopwatch()..start();
      await pool.disconnect();
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      await expectLater(call, throwsA(isA<Smb2Exception>()));
    });
  });

  group('native buffers', () {
    test('of writes sent to a closing worker are freed at once', () async {
      final pool = await connectPool(workers: 1);
      final w = poolWorkers(pool).single;
      final closing = w.close();
      final freed = Worker.debugBuffersFreed;
      await expectLater(
        w.call(
          WriteFile(scratch.path('closing.bin'), 4),
          buffer: nativeBuffer(4),
        ),
        throwsType(Smb2ErrorType.connection),
      );
      expect(w.debugHeldBuffers, 0);
      expect(Worker.debugBuffersFreed - freed, 1);
      await closing;
      await pool.disconnect();
    });

    test(
      'of writes a killed worker never ran are freed once it exits',
      () async {
        final pool = await connectPool(
          workers: 1,
          host: proxy.host,
          timeout: const Duration(seconds: 2),
        );
        final w = poolWorkers(pool).single;
        final freed = Worker.debugBuffersFreed;
        proxy.freeze();
        final writes = [
          for (var i = 0; i < 4; i++)
            w.call(
              WriteFile(scratch.path('killed_$i.bin'), 1 << 20),
              buffer: nativeBuffer(1 << 20),
            ),
        ];
        await Future<void>.delayed(const Duration(milliseconds: 200));
        w.killForTest();
        for (final write in writes) {
          await expectLater(write, throwsType(Smb2ErrorType.connection));
        }
        // The worker may still be in the frozen write; once its timeout lets
        // it return, the isolate exits and every buffer is freed.
        await eventually(() => w.debugHeldBuffers == 0);
        expect(Worker.debugBuffersFreed - freed, 4);
        proxy.thaw();
        await pool.disconnect();
      },
    );

    test('of writes the worker ran are freed on the reply', () async {
      final pool = await connectPool(workers: 1);
      try {
        final w = poolWorkers(pool).single;
        final freed = Worker.debugBuffersFreed;
        await pool.writeFile(scratch.path('replied.bin'), Uint8List(1024));
        await pool.writeFileRange(scratch.path('replied.bin'), Uint8List(8));
        expect(w.debugHeldBuffers, 0);
        expect(Worker.debugBuffersFreed - freed, 2);
      } finally {
        await pool.disconnect();
      }
    });
  });

  test('connect fails at once when a worker exits before connecting', () async {
    Worker.debugExitBeforeConnect = true;
    try {
      final watch = Stopwatch()..start();
      await expectLater(connectPool(), throwsType(Smb2ErrorType.connection));
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    } finally {
      Worker.debugExitBeforeConnect = false;
    }
  });

  group('handles and reconnects', () {
    test('a handle closed while it is opened again is not used', () async {
      final pool = await connectPool(workers: 1);
      try {
        final a = await pool.openFileWrite(scratch.path('closed_a.bin'));
        // A reconnect makes a stale; the next call on it reopens it.
        await poolWorkers(pool).single.failNext(1);
        await pool.stat(seedFile);
        // A file on the new worker, likely under a's old id.
        final victimPath = scratch.path('victim.bin');
        await pool.writeFile(victimPath, Uint8List.fromList('VVVV'.codeUnits));
        final victim = await pool.openFileWrite(victimPath);
        final write = pool.writeToHandle(a, Uint8List.fromList('XX'.codeUnits));
        await pool.closeHandle(a);
        await expectLater(write, throwsType(Smb2ErrorType.state));
        await pool.closeHandle(victim);
        expect(String.fromCharCodes(await pool.readFile(victimPath)), 'VVVV');
      } finally {
        await pool.disconnect();
      }
    });

    test(
      'a worker that crashes is reconnected without a failed call',
      () async {
        final pool = await connectPool();
        try {
          final w = poolWorkers(pool).first;
          w.crash();
          await eventually(
            () =>
                !identical(poolWorkers(pool).first, w) &&
                poolWorkers(pool).every((x) => x.isUsable),
          );
        } finally {
          await pool.disconnect();
        }
      },
    );

    test(
      'a cancelled request that hits a network failure reconnects',
      () async {
        final pool = await connectPool(workers: 1);
        try {
          final w = poolWorkers(pool).single;
          await w.failNext(1);
          final token = Smb2CancelToken();
          final abandoned = pool.stat(seedFile, cancelToken: token);
          token.cancel();
          await expectLater(abandoned, throwsType(Smb2ErrorType.cancelled));
          await eventually(() => !identical(poolWorkers(pool).single, w));
        } finally {
          await pool.disconnect();
        }
      },
    );

    test('a call that finds no worker says why the reconnect failed', () async {
      final pool = await connectPool(workers: 1, host: proxy.host);
      try {
        proxy
          ..mode = ProxyMode.refuse
          ..drop();
        // The first call fails over the dropped connection; the second one
        // finds the slot's worker dead and tries to reconnect it itself.
        for (var i = 0; i < 2; i++) {
          await expectLater(
            pool.stat(seedFile),
            throwsA(
              isA<Smb2Exception>()
                  .having((e) => e.isNetworkFailure, 'isNetworkFailure', isTrue)
                  .having(
                    (e) => e.message,
                    'message',
                    isNot(contains('worker isolate is gone')),
                  ),
            ),
          );
        }
      } finally {
        proxy.mode = ProxyMode.forward;
        await pool.disconnect();
      }
    });

    test('a timeout below a second bounds a request', () async {
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(milliseconds: 500),
      );
      try {
        // The frozen request times out (500 ms rounds up to 1 s, not down
        // to none), and the repeat goes over a new connection.
        proxy.freeze();
        final watch = Stopwatch()..start();
        await pool.echo();
        expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      } finally {
        proxy.thaw();
        await pool.disconnect();
      }
    });

    test('a worker that never answers fails the spawn with timeout', () async {
      Worker.debugNeverReady = true;
      Worker.debugSpawnMargin = const Duration(seconds: 1);
      try {
        await expectLater(
          connectPool(workers: 1, timeout: const Duration(seconds: 1)),
          throwsType(Smb2ErrorType.timeout),
        );
      } finally {
        Worker.debugNeverReady = false;
        Worker.debugSpawnMargin = const Duration(seconds: 15);
      }
    });
  });

  group('retries in the background', () {
    tearDown(() {
      Worker.debugConnectFailure = null;
      Smb2Pool.debugRefusedRetry = const Duration(minutes: 5);
    });

    test('a refused reconnect is retried slowly, then recovers', () async {
      final pool = await connectPool();
      try {
        Smb2Pool.debugRefusedRetry = const Duration(seconds: 3);
        Worker.debugConnectFailure = const Smb2Exception(
          'Refused for the test',
          type: Smb2ErrorType.auth,
        );
        final spawns = Worker.debugSpawns;
        poolWorkers(pool).first.crash();
        await eventually(() => Worker.debugSpawns == spawns + 1);
        // No fast retries for a refusal: still one attempt 1.5 s later.
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(Worker.debugSpawns, spawns + 1);
        // The other worker serves the calls meanwhile.
        expect((await pool.stat(seedFile)).size, seedSize);
        Worker.debugConnectFailure = null;
        await eventually(() => poolWorkers(pool).every((w) => w.isUsable));
      } finally {
        await pool.disconnect();
      }
    });

    test('calls get a refusal at once, without a login each', () async {
      final pool = await connectPool(workers: 1);
      try {
        Smb2Pool.debugRefusedRetry = const Duration(seconds: 3);
        Worker.debugConnectFailure = const Smb2Exception(
          'Refused for the test',
          type: Smb2ErrorType.auth,
        );
        final spawns = Worker.debugSpawns;
        poolWorkers(pool).single.crash();
        await eventually(() => Worker.debugSpawns == spawns + 1);
        for (var i = 0; i < 10; i++) {
          await expectLater(
            pool.stat(seedFile),
            throwsType(Smb2ErrorType.auth),
          );
        }
        expect(Worker.debugSpawns, spawns + 1);
        // The interval passes: one more login, which connects.
        Worker.debugConnectFailure = null;
        await eventually(() => poolWorkers(pool).single.isUsable);
        expect(Worker.debugSpawns, spawns + 2);
        expect((await pool.stat(seedFile)).size, seedSize);
      } finally {
        await pool.disconnect();
      }
    });

    test('a reconnect that fails on the network is retried soon', () async {
      final pool = await connectPool();
      try {
        Worker.debugConnectFailure = const Smb2Exception(
          'Network down for the test',
          type: Smb2ErrorType.connection,
        );
        final spawns = Worker.debugSpawns;
        poolWorkers(pool).first.crash();
        // The first attempt, then a retry 1 s later.
        await eventually(() => Worker.debugSpawns >= spawns + 2);
        Worker.debugConnectFailure = null;
        await eventually(() => poolWorkers(pool).every((w) => w.isUsable));
      } finally {
        await pool.disconnect();
      }
    });
  });
}
