// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The pool against real network faults, through a TCP proxy that cuts,
/// freezes and refuses connections, and the races around reconnects,
/// cancellation and native buffers.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/ffi/wake.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
// ignore: implementation_imports, what a worker does with its client
import 'package:dart_smb2/src/smb2_client.dart'
    show Smb2Pipeline, dropConnection;
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

import '_fixture.dart';

/// A write request's native buffer of [n] bytes, as the pool makes one.
int nativeBuffer(int n) => malloc<Uint8>(n).address;

void main() {
  final scratch = Scratch('network');
  late TcpProxy proxy;
  int alive = 0;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  setUp(() async {
    proxy = await TcpProxy.start();
    alive = Worker.debugAlive;
  });
  tearDown(() async {
    await proxy.close();
    // Nothing a test started outlives it.
    await eventually(() => Worker.debugAlive == alive);
  });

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

  group('connection checks', () {
    test('connectTimeout gives up on a host that does not answer', () async {
      proxy.mode = ProxyMode.blackhole;
      final clock = Stopwatch()..start();
      await expectLater(
        Smb2Pool.connect(
          host: proxy.host,
          share: server.share,
          user: server.user,
          password: server.password,
          workers: 1,
          connectTimeout: const Duration(seconds: 2),
        ),
        throwsA(
          isA<Smb2Exception>().having((e) => e.isNetworkFailure, 'net', true),
        ),
      );
      // Not the 30 seconds of the calls' timeout.
      expect(clock.elapsed, lessThan(const Duration(seconds: 10)));
    });

    test('connectTimeout leaves the calls their own timeout', () async {
      final pool = await Smb2Pool.connect(
        host: server.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        connectTimeout: const Duration(seconds: 1),
      );
      try {
        expect((await pool.stat(seedFile)).size, seedSize);
        expect((await pool.readFile(seedFile)).length, seedSize);
      } finally {
        await pool.disconnect();
      }
    });

    test('an idle worker whose line died reconnects before a call', () async {
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 2),
        idleCheck: const Duration(seconds: 1),
      );
      try {
        final spawns = Worker.debugSpawns;
        // The line goes silent; new ones still pass.
        proxy.freeze();
        await eventually(() => Worker.debugSpawns > spawns);
        await eventually(() => poolWorkers(pool).single.isUsable);
        final clock = Stopwatch()..start();
        expect((await pool.stat(seedFile)).size, seedSize);
        // The call did not wait out a timeout on the dead line.
        expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      } finally {
        await pool.disconnect();
      }
    });

    test('a worker idle that long checks its line before a call', () async {
      // Only the check before the call: the periodic one never runs.
      Smb2Pool.debugIdleTimer = false;
      addTearDown(() => Smb2Pool.debugIdleTimer = true);
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 20),
        idleCheck: const Duration(seconds: 1),
      );
      try {
        final handle = await pool.openFile(seedFile);
        proxy.freeze();
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        final clock = Stopwatch()..start();
        expect((await pool.stat(seedFile)).size, seedSize);
        // The echo found the line dead in its 5 s and the worker was
        // replaced at once, without the 5 s of a logoff nobody answers:
        // not the 20 s of the call's own timeout, then the same.
        const bound = Duration(seconds: 8);
        expect(clock.elapsed, lessThan(bound));
        // A handle's worker checks its line too, and the handle is opened
        // again on the new one.
        proxy.freeze();
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        clock.reset();
        expect(await pool.readFromHandle(handle, length: 16), hasLength(16));
        expect(clock.elapsed, lessThan(bound));
        await pool.closeHandle(handle);
      } finally {
        await pool.disconnect();
      }
    });

    test(
      'a call whose check cannot reconnect fails without a second try',
      () async {
        Smb2Pool.debugIdleTimer = false;
        addTearDown(() => Smb2Pool.debugIdleTimer = true);
        final pool = await Smb2Pool.connect(
          host: proxy.host,
          share: server.share,
          user: server.user,
          password: server.password,
          workers: 1,
          timeout: const Duration(seconds: 20),
          connectTimeout: const Duration(seconds: 2),
          idleCheck: const Duration(seconds: 1),
        );
        try {
          final handle = await pool.openFile(seedFile);
          // The line dies and the server stops taking connections.
          proxy.freeze();
          proxy.mode = ProxyMode.blackhole;
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          var spawns = Worker.debugSpawns;
          final clock = Stopwatch()..start();
          await expectLater(
            pool.stat(seedFile),
            throwsA(
              isA<Smb2Exception>().having(
                (e) => e.isNetworkFailure,
                'net',
                isTrue,
              ),
            ),
          );
          // One reconnect, the check's: the echo's 5 s and one connect of
          // 2 s, not a second connect after them.
          expect(Worker.debugSpawns - spawns, 1);
          expect(clock.elapsed, lessThan(const Duration(seconds: 11)));
          // A handle's call too.
          proxy.mode = ProxyMode.forward;
          await eventually(() => poolWorkers(pool).single.isUsable);
          await pool.readFromHandle(handle, length: 16);
          proxy.freeze();
          proxy.mode = ProxyMode.blackhole;
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          spawns = Worker.debugSpawns;
          await expectLater(
            pool.readFromHandle(handle, length: 16),
            throwsA(
              isA<Smb2Exception>().having(
                (e) => e.isNetworkFailure,
                'net',
                isTrue,
              ),
            ),
          );
          expect(Worker.debugSpawns - spawns, 1);
        } finally {
          proxy.mode = ProxyMode.forward;
          await pool.disconnect();
        }
      },
    );

    test('a close after a pause does not wait on a dead line', () async {
      Smb2Pool.debugIdleTimer = false;
      addTearDown(() => Smb2Pool.debugIdleTimer = true);
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 20),
        idleCheck: const Duration(seconds: 1),
      );
      try {
        final handle = await pool.openFile(seedFile);
        proxy.freeze();
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        final clock = Stopwatch()..start();
        await pool.closeHandle(handle);
        expect(clock.elapsed, lessThan(const Duration(seconds: 8)));
        expect((await pool.stat(seedFile)).size, seedSize);
      } finally {
        await pool.disconnect();
      }
    });

    test(
      'checkConnections replaces the dead lines, without idleCheck',
      () async {
        final pool = await Smb2Pool.connect(
          host: proxy.host,
          share: server.share,
          user: server.user,
          password: server.password,
          workers: 3,
          timeout: const Duration(seconds: 20),
        );
        try {
          final handle = await pool.openFile(seedFile);
          final spawns = Worker.debugSpawns;
          expect(await pool.checkConnections(), isTrue);
          expect(Worker.debugSpawns, spawns);
          proxy.freeze();
          final clock = Stopwatch()..start();
          expect(await pool.checkConnections(), isTrue);
          // The echo's 5 s for all of them together, and no logoff.
          expect(clock.elapsed, lessThan(const Duration(seconds: 8)));
          expect(Worker.debugSpawns, spawns + 3);
          clock.reset();
          expect((await pool.stat(seedFile)).size, seedSize);
          expect(await pool.readFromHandle(handle, length: 16), hasLength(16));
          expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
          await pool.closeHandle(handle);
        } finally {
          await pool.disconnect();
        }
        await expectLater(
          pool.checkConnections(),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.state,
            ),
          ),
        );
        pool.pauseChecks();
      },
    );

    test('checkConnections leaves a worker in a call alone', () async {
      final pool = await connectPool(workers: 1, host: proxy.host);
      try {
        final probes = Smb2Pool.debugProbes;
        proxy.holdReplies();
        final call = pool.stat(seedFile);
        await eventually(() => poolWorkers(pool).single.load == 1);
        expect(await pool.checkConnections(), isTrue);
        expect(Smb2Pool.debugProbes, probes);
        proxy.thaw();
        expect((await call).size, seedSize);
      } finally {
        await pool.disconnect();
      }
    });

    test('a cancel ends the wait of checkConnections', () async {
      final pool = await connectPool(workers: 1, host: proxy.host);
      try {
        proxy.freeze();
        final token = Smb2CancelToken();
        final check = pool.checkConnections(cancelToken: token);
        token.cancel();
        await expectLater(
          check,
          throwsA(
            isA<Smb2Exception>().having((e) => e.isCancelled, 'cancel', isTrue),
          ),
        );
        proxy.thaw();
      } finally {
        await pool.disconnect();
      }
    });

    test('pauseChecks stops the echoes and the retries until '
        'checkConnections', () async {
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 5),
        idleCheck: const Duration(seconds: 1),
      );
      try {
        pool.pauseChecks();
        var probes = Smb2Pool.debugProbes;
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        expect(Smb2Pool.debugProbes, probes);
        // A call still works, after its own check.
        expect((await pool.stat(seedFile)).size, seedSize);
        // The server goes away: the call fails, and nothing retries.
        proxy
          ..mode = ProxyMode.refuse
          ..drop();
        await expectLater(pool.stat(seedFile), throwsA(isA<Smb2Exception>()));
        await eventually(() => poolWorkers(pool).single.isDead);
        final spawns = Worker.debugSpawns;
        await Future<void>.delayed(const Duration(milliseconds: 2500));
        expect(Worker.debugSpawns, spawns);
        // Still away: said without an error. Back: reconnected at once.
        expect(await pool.checkConnections(), isFalse);
        proxy.mode = ProxyMode.forward;
        expect(await pool.checkConnections(), isTrue);
        // The echoes on a timer are back too.
        probes = Smb2Pool.debugProbes;
        await eventually(() => Smb2Pool.debugProbes > probes);
      } finally {
        proxy.mode = ProxyMode.forward;
        await pool.disconnect();
      }
    });

    test('an echo goes before a call only after that long idle', () async {
      Smb2Pool.debugIdleTimer = false;
      addTearDown(() => Smb2Pool.debugIdleTimer = true);
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        idleCheck: const Duration(seconds: 1),
      );
      try {
        final probes = Smb2Pool.debugProbes;
        await pool.stat(seedFile);
        await pool.stat(seedFile);
        expect(Smb2Pool.debugProbes, probes);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        await pool.stat(seedFile);
        expect(Smb2Pool.debugProbes, probes + 1);
      } finally {
        await pool.disconnect();
      }
    });

    group('a handle call that waits for the check', () {
      late Smb2Pool pool;
      late Smb2PoolHandle handle;
      late String file;
      setUp(() async {
        // Only the check before the call: the periodic one never runs.
        Smb2Pool.debugIdleTimer = false;
        addTearDown(() => Smb2Pool.debugIdleTimer = true);
        pool = await Smb2Pool.connect(
          host: proxy.host,
          share: server.share,
          user: server.user,
          password: server.password,
          workers: 1,
          idleCheck: const Duration(seconds: 1),
          pipelined: pipelinedRun,
        );
        file = scratch.path('checked_${Random().nextInt(1 << 30)}.bin');
        handle = await pool.openFileWrite(file, truncate: true);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
      });
      tearDown(() => pool.disconnect());

      test('sends the bytes it was given, not those changed after', () async {
        final probes = Smb2Pool.debugProbes;
        final data = Uint8List(64)..fillRange(0, 64, 1);
        final write = handle.write(data);
        // The write waits for an echo: the caller reuses its buffer.
        expect(Smb2Pool.debugProbes, probes + 1);
        data.fillRange(0, 64, 2);
        await write;
        await handle.close();
        expect(await pool.readFile(file), Uint8List(64)..fillRange(0, 64, 1));
      });

      test('nor does a whole-file write send those', () async {
        final probes = Smb2Pool.debugProbes;
        final data = Uint8List(64)..fillRange(0, 64, 1);
        final write = pool.writeFile('$file.whole', data);
        expect(Smb2Pool.debugProbes, probes + 1);
        data.fillRange(0, 64, 2);
        await write;
        await handle.close();
        expect(
          await pool.readFile('$file.whole'),
          Uint8List(64)..fillRange(0, 64, 1),
        );
      });

      test('is sent before a close that follows it at once', () async {
        final probes = Smb2Pool.debugProbes;
        final data = Uint8List.fromList(List.generate(64, (i) => i));
        var written = false;
        final write = handle.write(data).then((_) => written = true);
        expect(Smb2Pool.debugProbes, probes + 1);
        final close = handle.close();
        // A call after the close still fails at once.
        await expectLater(
          handle.write(data),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.state,
            ),
          ),
        );
        await close;
        // The close completes after the write it waited for.
        expect(written, isTrue);
        await write;
        expect(await pool.readFile(file), data);
      });

      test('keeps its order, with a cancel token or without', () async {
        final token = Smb2CancelToken();
        final probes = Smb2Pool.debugProbes;
        final first = handle.write(
          Uint8List(100)..fillRange(0, 100, 1),
          cancelToken: token,
        );
        final second = handle.write(Uint8List(100)..fillRange(0, 100, 2));
        final third = pool.writeToHandle(
          handle,
          Uint8List(4)..fillRange(0, 4, 3),
          cancelToken: token,
        );
        final cut = pool.ftruncateHandle(handle, 10);
        await Future.wait([first, second, third, cut]);
        expect(Smb2Pool.debugProbes, probes + 1);
        await handle.close();
        expect(await pool.readFile(file), [3, 3, 3, 3, 2, 2, 2, 2, 2, 2]);
      });

      test('is sent before a disconnect that follows it at once', () async {
        final data = Uint8List.fromList(List.generate(64, (i) => i));
        final writes = [
          handle.write(data),
          pool.writeFile('$file.whole', data),
        ];
        final gone = pool.disconnect();
        expect(pool.isClosed, isTrue);
        await expectLater(
          pool.stat(file),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.state,
            ),
          ),
        );
        await Future.wait(writes);
        await gone;
        final other = await connectPool(workers: 1);
        expect(await other.readFile(file), data);
        expect(await other.readFile('$file.whole'), data);
        await other.disconnect();
      });

      test('holds up a disconnect for its echo only', () async {
        proxy
          ..mode = ProxyMode.blackhole
          ..freeze();
        final write = handle.write(Uint8List(64));
        final clock = Stopwatch()..start();
        await Future.wait([
          expectLater(write, throwsA(isA<Smb2Exception>())),
          pool.disconnect(),
        ]);
        expect(clock.elapsed, lessThan(const Duration(seconds: 9)));
      });
    });

    test(
      'calls made together after an idle are spread over the workers',
      () async {
        Smb2Pool.debugIdleTimer = false;
        addTearDown(() => Smb2Pool.debugIdleTimer = true);
        for (final idle in [const Duration(seconds: 1), Duration.zero]) {
          final pool = await Smb2Pool.connect(
            host: proxy.host,
            share: server.share,
            user: server.user,
            password: server.password,
            workers: 5,
            interactiveWorkers: 1,
            idleCheck: idle,
            pipelined: pipelinedRun,
          );
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          // Without idleCheck the app's own check is under way.
          final check = idle == Duration.zero ? pool.checkConnections() : null;
          final workers = poolWorkers(pool);
          final peak = List.filled(5, 0);
          final stats = [
            for (var i = 0; i < 100; i++)
              pool.stat(seedFile).then((_) {
                for (final (i, w) in workers.indexed) {
                  peak[i] = max(peak[i], w.load);
                }
              }),
          ];
          await Future.wait(stats);
          await check;
          expect(peak.reduce(max), lessThan(45), reason: '$peak');
          expect(peak.reduce(min), greaterThan(5), reason: '$peak');
          await pool.disconnect();
        }
      },
    );

    test('a close on a dead line does not wait for the reconnect', () async {
      Smb2Pool.debugIdleTimer = false;
      addTearDown(() => Smb2Pool.debugIdleTimer = true);
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        timeout: const Duration(seconds: 12),
        idleCheck: const Duration(seconds: 1),
      );
      try {
        final handle = await pool.openFile(seedFile);
        proxy
          ..mode = ProxyMode.blackhole
          ..freeze();
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        final clock = Stopwatch()..start();
        await handle.close();
        expect(clock.elapsed, lessThan(const Duration(seconds: 8)));
      } finally {
        proxy.mode = ProxyMode.forward;
        await pool.disconnect();
      }
    });

    test('a line that drops has the idle others checked', () async {
      final pool = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 3,
        timeout: const Duration(seconds: 2),
      );
      try {
        final spawns = Worker.debugSpawns;
        proxy.freeze();
        // One call finds its line dead; the two idle workers are probed
        // and reconnect too.
        expect((await pool.stat(seedFile)).size, seedSize);
        await eventually(() => Worker.debugSpawns >= spawns + 3);
        await eventually(() => poolWorkers(pool).every((w) => w.isUsable));
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('a dead line does not add up the timeouts', () {
    /// Runs [body] in an isolate of its own on a client connected through
    /// [proxy], whose links [fail] kills in between.
    Future<int> onClient(
      void Function() fail,
      int Function(Smb2Client client, void Function() failLine) body, {
      int timeout = 4,
    }) async {
      final requests = ReceivePort();
      final run = _isolated(proxy.host, requests.sendPort, timeout, body);
      final sub = requests.listen((reply) {
        fail();
        File(reply as String).writeAsStringSync('done');
      });
      try {
        return await run;
      } finally {
        await sub.cancel();
      }
    }

    test('an async call after a sync one that lost it fails at once', () async {
      final ms = await onClient(proxy.drop, _statAfterLostClose);
      expect(ms, lessThan(1500));
    });

    test('a disconnect waits for one unanswered close, not for each', () async {
      final ms = await onClient(proxy.freeze, _disconnectWithHandles);
      // One timeout of 4 s for the first of the six, none after it.
      expect(ms, lessThan(9000));
    });

    test('a connection dropped with a watch on sends nothing', () async {
      final ms = await onClient(proxy.freeze, _dropWithWatch);
      expect(ms, lessThan(1000));
    });

    test('checkConnections after closes nobody waits for', () async {
      final p = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 12),
      );
      try {
        for (var i = 0; i < 3; i++) {
          await p.openFile(seedFile);
        }
        proxy.freeze();
        // As the garbage collector does with a handle left open.
        final worker = poolWorkers(p).single;
        for (var id = 1; id <= 3; id++) {
          worker.post(CloseHandle(id));
        }
        final clock = Stopwatch()..start();
        expect(await p.checkConnections(), isTrue);
        // 5 s for the first close and 5 for its echo at most, and a second
        // of libsmb2's clock for each; then the reconnect.
        expect(clock.elapsed, lessThan(const Duration(seconds: 14)));
        expect((await p.stat(seedFile)).size, greaterThan(0));
      } finally {
        await p.disconnect();
      }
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

  group('a server that hangs', () {
    test('times out an open and a listing, without a crash', () async {
      // libsmb2 once freed the reply of an open twice when it timed out
      // (issue #3).
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 1),
      );
      try {
        for (final call in <Future<Object?> Function()>[
          () => pool.openFile(seedFile),
          () => pool.listDirectory(''),
          () => pool.readFile(seedFile),
        ]) {
          proxy
            ..mode = ProxyMode.blackhole
            ..freeze();
          await expectLater(
            call(),
            throwsA(
              isA<Smb2Exception>().having(
                (e) => e.isNetworkFailure,
                'isNetworkFailure',
                isTrue,
              ),
            ),
          );
          proxy.mode = ProxyMode.forward;
          expect((await pool.stat(seedFile)).size, seedSize);
        }
      } finally {
        proxy.mode = ProxyMode.forward;
        await pool.disconnect();
      }
    });

    test('the reconnect closes the session of a line gone silent, with its '
        'files', () async {
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 2),
      );
      final other = await connectPool(workers: 1);
      try {
        final path = scratch.path('held.bin');
        final h = await pool.openFileWrite(path, truncate: true);
        await pool.writeToHandle(h, pattern(10));
        await expectLater(
          other.deleteFile(path),
          throwsType(Smb2ErrorType.inUse),
        );
        final old = poolWorkers(pool).single.session;
        expect(old, isNot(0));
        // The server never hears that this line is gone.
        proxy.freeze();
        expect(await pool.fileSize(path), 10);
        expect(poolWorkers(pool).single.session, isNot(old));
        // The file was open on the old session only.
        await other.deleteFile(path);
      } finally {
        await pool.disconnect();
        await other.disconnect();
      }
    });

    test('a line cut in the middle of a batch of copies leaves every file and '
        'no temporary one', () async {
      final direct = await connectPool();
      final pool = await connectPool(workers: 1, host: proxy.host);
      try {
        final src = scratch.path('cut_src'), dst = scratch.path('cut_dst');
        await direct.mkdir(src);
        await Future.wait([
          for (var i = 0; i < 100; i++)
            direct.writeFile('$src/f$i', pattern(100 + i, i)),
        ]);
        var cut = false;
        final left = <String>[];
        await pool.copyTree(
          src,
          dst,
          onProgress: (copied, _) {
            if (cut || copied == 0) return;
            cut = true;
            // The second batch: the server makes its temporary files, and
            // the pool never hears of them.
            proxy.holdReplies();
            Timer(const Duration(milliseconds: 500), () async {
              for (final e in await direct.listDirectory(dst)) {
                if (e.name.contains('.part-')) left.add(e.name);
              }
              proxy.drop();
            });
          },
        );
        expect(left, isNotEmpty);
        final names = [for (final e in await direct.listDirectory(dst)) e.name];
        expect(names, unorderedEquals([for (var i = 0; i < 100; i++) 'f$i']));
        for (var i = 0; i < 100; i++) {
          expect(await direct.readFile('$dst/f$i'), pattern(100 + i, i));
        }
      } finally {
        await pool.disconnect();
        await direct.disconnect();
      }
    });

    test('a session id that a live worker has is not closed', () async {
      final pool = await connectPool(host: proxy.host);
      try {
        final [a, b] = poolWorkers(pool);
        // As a server that restarted and gave b the id a had.
        a.session = b.session;
        final spawns = Worker.debugSpawns;
        await a.failNext(1);
        await Future.wait([for (var i = 0; i < 6; i++) pool.stat('')]);
        await Future.wait([for (var i = 0; i < 6; i++) pool.stat('')]);
        expect(Worker.debugSpawns, spawns + 1);
        expect(poolWorkers(pool), contains(same(b)));
      } finally {
        await pool.disconnect();
      }
    });

    test('a small upload cancelled on a line gone silent ends in seconds, and '
        'the pool goes on', () async {
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 12),
      );
      final tmp = Directory.systemTemp.createTempSync('dart_smb2_up');
      try {
        final local = File('${tmp.path}/up.bin')
          ..writeAsBytesSync(pattern(5000));
        final token = Smb2CancelToken();
        proxy.freeze();
        final clock = Stopwatch()..start();
        final upload = pool.uploadFile(
          local.path,
          scratch.path('silent.bin'),
          cancelToken: token,
        );
        Future<void>.delayed(
          const Duration(milliseconds: 300),
          token.cancel,
        ).ignore();
        await expectLater(upload, throwsType(Smb2ErrorType.cancelled));
        expect(clock.elapsed, lessThan(const Duration(seconds: 8)));
        expect((await pool.stat(scratch.dir)).isDirectory, isTrue);
      } finally {
        tmp.deleteSync(recursive: true);
        await pool.disconnect();
      }
    });

    test('an upload the lost connection ended leaves no temporary file once '
        'the pool is connected again', () async {
      final pool = await connectPool(host: proxy.host);
      final direct = await connectPool(workers: 1);
      final tmp = Directory.systemTemp.createTempSync('dart_smb2_up');
      try {
        final local = File('${tmp.path}/up.bin')
          ..writeAsBytesSync(pattern(4 << 20, 7));
        final remote = scratch.path('cut_upload.bin');
        await expectLater(
          pool.uploadFile(
            local.path,
            remote,
            chunkSize: 1 << 20,
            onProgress: (_, _) {
              proxy.mode = ProxyMode.refuse;
              proxy.drop();
            },
          ),
          throwsA(
            isA<Smb2Exception>().having((e) => e.isNetworkFailure, 'net', true),
          ),
        );
        Future<List<String>> parts() async => [
          for (final e in await direct.listDirectory(scratch.dir))
            if (e.name.startsWith('cut_upload')) e.name,
        ];
        expect(await parts(), [contains('.part-')]);
        proxy.mode = ProxyMode.forward;
        // The retry in the background is enough: no call is made.
        final clock = Stopwatch()..start();
        while ((await parts()).isNotEmpty && clock.elapsed.inSeconds < 20) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        expect(await parts(), isEmpty);
      } finally {
        proxy.mode = ProxyMode.forward;
        tmp.deleteSync(recursive: true);
        await pool.disconnect();
        await direct.disconnect();
      }
    });

    test(
      'mid-upload leaves a whole file and no temporary one',
      // The connection that hung keeps the temporary file open on the
      // server. The pool opens it sharing delete (smb2_open2), so the
      // rename over the new connection goes through instead of failing
      // with SHARING_VIOLATION.
      () async {
        final pool = await connectPool(
          workers: 1,
          host: proxy.host,
          timeout: const Duration(seconds: 2),
        );
        final tmp = Directory.systemTemp.createTempSync('dart_smb2_up');
        try {
          const size = 4 << 20;
          final local = File('${tmp.path}/up.bin')
            ..writeAsBytesSync(pattern(size, 7));
          final remote = scratch.path('hung_upload.bin');
          var frozen = false;
          final sent = await pool.uploadFile(
            local.path,
            remote,
            chunkSize: 1 << 20,
            onProgress: (sent, _) {
              // The connection that holds the write handle stays open on
              // the server, which never hears from it again.
              if (!frozen && sent >= 1 << 20) {
                frozen = true;
                proxy.freeze();
              }
            },
          );
          expect(sent, size);
          expect(
            sameBytes(await pool.readFile(remote), pattern(size, 7)),
            isTrue,
          );
          expect(
            (await pool.listDirectory(scratch.dir)).map((e) => e.name),
            isNot(contains(contains('.part-'))),
          );
        } finally {
          tmp.deleteSync(recursive: true);
          await pool.disconnect();
        }
      },
    );
  });

  group('cancellation', () {
    test('ends a connect the server does not answer at once', () async {
      proxy.mode = ProxyMode.blackhole;
      final token = Smb2CancelToken();
      final connecting = Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 2,
        cancelToken: token,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      token.cancel();
      await expectLater(connecting, throwsType(Smb2ErrorType.cancelled));
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      await expectLater(
        Smb2Pool.connect(
          host: server.host,
          share: server.share,
          user: server.user,
          password: server.password,
          cancelToken: token,
        ),
        throwsType(Smb2ErrorType.cancelled),
      );
    });

    test('ends a share listing the server does not answer at once', () async {
      proxy.mode = ProxyMode.blackhole;
      final token = Smb2CancelToken();
      final listing = Smb2Pool.listSharesOn(
        host: proxy.host,
        user: server.user,
        password: server.password,
        cancelToken: token,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final clock = Stopwatch()..start();
      token.cancel();
      await expectLater(listing, throwsType(Smb2ErrorType.cancelled));
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      await expectLater(
        Smb2Pool.listSharesOn(host: server.host, cancelToken: token),
        throwsType(Smb2ErrorType.cancelled),
      );
    });

    test('a cancelled share listing still logs off', () async {
      // Its own user, so the sessions of the other tests do not count. The
      // listing's isolate is in the connect when the token comes; once the
      // server answers it lists, logs off and frees its context.
      proxy.holdNewReplies = true;
      final token = Smb2CancelToken();
      final listing = Smb2Pool.listSharesOn(
        host: proxy.host,
        user: emptyPasswordUser,
        password: '',
        cancelToken: token,
      );
      await eventually(() => proxy.forwarded > 0);
      token.cancel();
      await expectLater(listing, throwsType(Smb2ErrorType.cancelled));
      proxy
        ..holdNewReplies = false
        ..releaseReplies();
      // A killed isolate would leave its session open from here on.
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await sessionsOf(emptyPasswordUser), isEmpty);
    });

    test('a cancelled connect still logs its workers off', () async {
      // As the share listing above: the workers are in their connect when
      // the token comes, and connect once the server answers.
      proxy.holdNewReplies = true;
      final token = Smb2CancelToken();
      final connecting = Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: emptyPasswordUser,
        password: '',
        workers: 2,
        cancelToken: token,
      );
      await eventually(() => proxy.forwarded >= 2);
      token.cancel();
      await expectLater(connecting, throwsType(Smb2ErrorType.cancelled));
      proxy
        ..holdNewReplies = false
        ..releaseReplies();
      // A killed isolate would leave its session open from here on.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(await sessionsOf(emptyPasswordUser), isEmpty);
    });

    test('ends a call waiting for a reconnect at once', () async {
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 2),
      );
      try {
        proxy
          ..mode = ProxyMode.blackhole
          ..freeze();
        // Times out, then waits for a reconnect that cannot connect.
        final first = pool.stat(seedFile)..ignore();
        await eventually(() => poolWorkers(pool).single.isDead);
        final token = Smb2CancelToken();
        final second = pool.stat(seedFile, cancelToken: token);
        // Until it waits for the reconnect.
        await pumpEventQueue();
        final watch = Stopwatch()..start();
        token.cancel();
        await expectLater(second, throwsType(Smb2ErrorType.cancelled));
        expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
        await first.then<void>((_) {}, onError: (Object _) {});
      } finally {
        proxy
          ..mode = ProxyMode.forward
          ..thaw();
        await pool.disconnect();
      }
    });

    test('of one caller does not fail the others sharing a reopen', () async {
      final pool = await connectPool(workers: 1);
      try {
        final handle = await pool.openFile(seedFile);
        // A reconnect makes the handle stale: the next calls reopen it.
        await poolWorkers(pool).single.failNext(1);
        await pool.stat(seedFile);
        final token = Smb2CancelToken();
        final a = pool.readFromHandle(handle, length: 8, cancelToken: token);
        final b = pool.readFromHandle(handle, length: 8);
        token.cancel();
        await expectLater(a, throwsType(Smb2ErrorType.cancelled));
        expect((await b).length, 8);
        await pool.closeHandle(handle);
      } finally {
        await pool.disconnect();
      }
    });

    test('of a request leaves it in the worker\'s load', () async {
      final pool = await connectPool();
      try {
        final w = poolWorkers(pool).first;
        await w.hangNext();
        final token = Smb2CancelToken();
        final hung = w.call(const Stat(seedFile), cancelToken: token);
        token.cancel();
        await expectLater(hung, throwsType(Smb2ErrorType.cancelled));
        // The worker never answers it: it still counts.
        expect(w.load, 1);
      } finally {
        await pool.disconnect();
      }
    });

    test('works on echo', () async {
      final pool = await connectPool(workers: 1);
      try {
        final token = Smb2CancelToken()..cancel();
        await expectLater(
          pool.echo(cancelToken: token),
          throwsType(Smb2ErrorType.cancelled),
        );
        await pool.echo();
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('cleanup after cancel', () {
    test('opens cancelled in flight leave no handle open', () async {
      final pool = await connectPool(workers: 1);
      try {
        final w = poolWorkers(pool).single;
        final calls = <Future<Object?>>[];
        for (var i = 0; i < 20; i++) {
          final token = Smb2CancelToken();
          calls
            ..add(pool.openFile(seedFile, cancelToken: token))
            ..add(pool.openFileWithSize(seedFile, cancelToken: token));
          token.cancel();
        }
        for (final c in calls) {
          await expectLater(c, throwsType(Smb2ErrorType.cancelled));
        }
        // On a sync worker the first count is answered after every open:
        // by then each abandoned reply has arrived and sent its close,
        // which the worker runs before the second count. A pipelined
        // worker answers the count beside the opens in flight, so the
        // wait is for their answers.
        await w.handleCount();
        await eventually(() async => w.load == 0);
        expect(await w.handleCount(), 0);
      } finally {
        await pool.disconnect();
      }
    });

    test('reads cancelled in flight free their buffers', () async {
      final pool = await connectPool(workers: 1);
      try {
        final w = poolWorkers(pool).single;
        for (var i = 0; i < 20; i++) {
          final token = Smb2CancelToken();
          final read = pool.readFile(seedFile, cancelToken: token);
          token.cancel();
          await expectLater(read, throwsType(Smb2ErrorType.cancelled));
        }
        await w.handleCount();
        // A pipelined worker answers a read sent before its cancel once
        // libsmb2 is done with the buffer, which may be after the count.
        await eventually(() async => w.load == 0);
        expect(w.debugHeldBuffers, 0);
      } finally {
        await pool.disconnect();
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

  group('closing before a delete or rename', () {
    late Smb2Pool pool;
    // The rename or delete goes to another worker than the close: only the
    // close's reply orders them.
    setUp(() async => pool = await connectPool(workers: 4));
    tearDown(() => pool.disconnect());

    test('a stream left early does not hold up a delete or rename', () async {
      final path = scratch.path('left_early.bin');
      await pool.writeFile(path, Uint8List(16 << 20));
      for (var i = 0; i < 10; i++) {
        // Leaving closes without waiting: the close may queue behind the
        // read ahead, while the rename goes to another worker.
        await for (final _ in pool.streamFile(path)) {
          break;
        }
        await pool.rename(path, '$path.moved');
        await for (final _ in pool.streamFile('$path.moved')) {
          break;
        }
        await pool.rename('$path.moved', path);
      }
      await for (final _ in pool.streamFile(path)) {
        break;
      }
      await pool.deleteFile(path);
      expect(await pool.exists(path), isFalse);
    });

    test('a stream left early does not hold up its directory', () async {
      final dir = scratch.path('left_early_dir');
      await pool.mkdir(dir);
      await pool.writeFile('$dir/f.bin', Uint8List(16 << 20));
      for (var i = 0; i < 10; i++) {
        await for (final _ in pool.streamFile('$dir/f.bin')) {
          break;
        }
        await pool.rename(dir, '$dir.moved');
        // A path written another way names the same file.
        await for (final _ in pool.streamFile('$dir.moved//f.bin')) {
          break;
        }
        await pool.rename('/$dir.moved/', dir);
      }
      await pool.deleteFile('$dir/f.bin');
      await pool.rmdir(dir);
    });

    test('a file closed by closeHandle, a stream or withFile can go', () async {
      for (var i = 0; i < 20; i++) {
        final path = scratch.path('close_then_delete_$i.bin');
        await pool.writeFile(path, Uint8List(256 * 1024));
        final h = await pool.openFile(path);
        await pool.closeHandle(h);
        await pool.rename(path, '$path.a');
        await pool.streamFile('$path.a', chunkSize: 64 * 1024).drain<void>();
        await pool.rename('$path.a', '$path.b');
        await pool.withFile('$path.b', (f) => f.read(length: 16));
        await pool.streamWrite('$path.c', Stream.value(Uint8List(16)));
        await pool.rename('$path.c', '$path.d');
        await pool.deleteFile('$path.b');
        await pool.deleteFile('$path.d');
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

  group('abandoned requests', () {
    test('a call cancelled while it waits is skipped', () async {
      final pool = await connectPool(workers: 1);
      try {
        final w = poolWorkers(pool).single;
        final path = scratch.path('skipped.bin');
        final before = await w.skipped();
        // The worker is busy: the write waits behind it, and its token
        // comes while another call is in progress.
        w.busy(500);
        final token = Smb2CancelToken();
        final write = pool.writeFile(path, Uint8List(1024), cancelToken: token);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        token.cancel();
        await expectLater(write, throwsType(Smb2ErrorType.cancelled));
        expect(await w.skipped(), before + 1);
        expect(await pool.exists(path), isFalse);
        expect(w.debugHeldBuffers, 0);
        // The calls after it run.
        expect((await pool.stat(seedFile)).size, seedSize);
      } finally {
        await pool.disconnect();
      }
    });

    test('free the write buffer and the read buffer they get back', () async {
      final pool = await connectPool(workers: 1);
      try {
        final w = poolWorkers(pool).single;
        final writes = Worker.debugBuffersFreed;
        final reads = Worker.debugReadBuffersFreed;
        final t1 = Smb2CancelToken();
        final write = pool.writeFile(
          scratch.path('abandoned.bin'),
          Uint8List(1024),
          cancelToken: t1,
        );
        t1.cancel();
        await expectLater(write, throwsType(Smb2ErrorType.cancelled));
        // The write is over: the read's token cannot reach a sync worker
        // still in the write, which would drop it as another call's.
        await w.handleCount();
        final t2 = Smb2CancelToken();
        final read = pool.readFile(seedFile, cancelToken: t2);
        t2.cancel();
        await expectLater(read, throwsType(Smb2ErrorType.cancelled));
        // Answered after both: their replies have arrived by then.
        await w.handleCount();
        expect(Worker.debugBuffersFreed - writes, 1);
        // A sync worker's read is skipped or interrupted before it reads,
        // and brings no buffer back. A pipelined one's is skipped when the
        // cancel comes first, or runs, and its reply's buffer is freed.
        expect(
          Worker.debugReadBuffersFreed - reads,
          pipelinedRun ? lessThanOrEqualTo(1) : 0,
        );
        expect(w.debugHeldBuffers, 0);
      } finally {
        await pool.disconnect();
      }
    });
  });

  group('cancel on a stuck network', () {
    late Smb2Pool pool;
    setUp(
      () async => pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 8),
      ),
    );
    tearDown(() async {
      proxy.thaw();
      await pool.disconnect();
    });

    /// Freezes the network once [call] has received its first chunk, then
    /// cancels: the call must end within a second.
    Future<void> endsAtOnce(
      Future<Object?> Function(Smb2CancelToken token, void Function() first)
      call,
    ) async {
      final token = Smb2CancelToken();
      final sinceCancel = Stopwatch();
      var frozen = false;
      void first() {
        if (frozen) return;
        frozen = true;
        proxy.freeze();
        Timer(const Duration(milliseconds: 300), () {
          sinceCancel.start();
          token.cancel();
        });
      }

      await expectLater(
        call(token, first).whenComplete(sinceCancel.stop),
        throwsType(Smb2ErrorType.cancelled),
      );
      expect(sinceCancel.elapsed, lessThan(const Duration(seconds: 1)));
    }

    test('downloadToFile', () async {
      final dir = await Directory.systemTemp.createTemp('dart_smb2_');
      try {
        await endsAtOnce(
          (token, first) => pool.downloadToFile(
            seedFile,
            '${dir.path}/out.bin',
            chunkSize: 64 * 1024,
            cancelToken: token,
            onProgress: (_, _) => first(),
          ),
        );
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('streamFile', () async {
      await endsAtOnce(
        (token, first) => pool
            .streamFile(seedFile, chunkSize: 64 * 1024, cancelToken: token)
            .map((_) => first())
            .drain<void>(),
      );
    });

    test('cancelling a stream subscription', () async {
      final first = Completer<void>();
      final sub = pool.streamFile(seedFile, chunkSize: 64 * 1024).listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      proxy.freeze();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final watch = Stopwatch()..start();
      await sub.cancel();
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('withFile', () async {
      await endsAtOnce(
        (token, first) => pool.withFile(seedFile, (file) async {
          await file.read(length: 1024);
          first();
          return file.read(offset: 1024, length: 1024);
        }, cancelToken: token),
      );
    });
  });

  group('a cancel frees its sync worker', () {
    const size = 2 * 1024 * 1024;
    final data = Uint8List.fromList(
      List.generate(size, (i) => (i * 31 + 7) >> 3 & 0xff),
    );
    late Smb2Pool pool;
    late String file;
    setUp(() async {
      file = scratch.path('interrupted_${Random().nextInt(1 << 30)}.bin');
      final direct = await connectPool(workers: 1);
      try {
        await direct.writeFile(file, data);
      } finally {
        await direct.disconnect();
      }
      pool = await connectPool(
        workers: 1,
        host: proxy.host,
        pipelined: false,
        timeout: const Duration(seconds: 20),
      );
    });
    tearDown(() async {
      proxy.releaseReplies();
      await pool.disconnect();
    });

    /// Holds the server's replies, cancels [call] once its request is out,
    /// and checks that the worker goes on while the reply is still held:
    /// the next call's request goes out, and once the replies pass it
    /// answers on the same connection.
    Future<void> freesTheWorker(
      Future<Object?> Function(Smb2CancelToken token) call,
    ) async {
      final spawns = Worker.debugSpawns;
      proxy.holdReplies();
      final before = proxy.sentBytes;
      final token = Smb2CancelToken();
      final cancelled = call(token);
      await eventually(() => proxy.sentBytes > before);
      token.cancel();
      await expectLater(cancelled, throwsType(Smb2ErrorType.cancelled));
      final sent = proxy.sentBytes;
      final next = pool.stat(file);
      await eventually(() => proxy.sentBytes > sent);
      proxy.releaseReplies();
      expect((await next).size, size);
      expect(Worker.debugSpawns, spawns);
      expect(proxy.forwarded, 1);
    }

    test('from a read of a handle, which reads on', () async {
      final handle = await pool.openFile(file);
      await freesTheWorker(
        (token) =>
            pool.readFromHandle(handle, length: size, cancelToken: token),
      );
      expect(
        await pool.readFromHandle(handle, offset: 4096, length: 65536),
        data.sublist(4096, 4096 + 65536),
      );
      await pool.closeHandle(handle);
    });

    test('from readFileRange', () async {
      await freesTheWorker(
        (token) => pool.readFileRange(file, length: size, cancelToken: token),
      );
      expect(
        await pool.readFileRange(file, offset: 1000, length: 5000),
        data.sublist(1000, 6000),
      );
    });

    test('from a write, whose buffer is freed', () async {
      final other = scratch.path('interrupted_write.bin');
      final handle = await pool.openFileWrite(other);
      await freesTheWorker(
        (token) => pool.writeToHandle(handle, data, cancelToken: token),
      );
      await pool.closeHandle(handle);
      await pool.writeFile(other, data.sublist(0, 4096));
      expect(await pool.readFile(other), data.sublist(0, 4096));
    });

    test('from a listing', () async {
      await freesTheWorker(
        (token) => pool.listDirectory(scratch.dir, cancelToken: token),
      );
      expect(
        (await pool.listDirectory(scratch.dir)).map((e) => e.name),
        contains(file.split('/').last),
      );
    });

    test('from an open, whose handle the server closes', () async {
      await freesTheWorker((token) => pool.openFile(file, cancelToken: token));
      // The open completed without a caller: closed, the file can go.
      await eventually(() async => await openCountOn(file) == 0);
    });

    test('but not from a rename, which runs to its end', () async {
      final renamed = '$file.renamed';
      proxy.holdReplies();
      final before = proxy.sentBytes;
      final token = Smb2CancelToken();
      final cancelled = pool.rename(file, renamed, cancelToken: token);
      await eventually(() => proxy.sentBytes > before);
      token.cancel();
      await expectLater(cancelled, throwsType(Smb2ErrorType.cancelled));
      final sent = proxy.sentBytes;
      final next = pool.exists(renamed);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(proxy.sentBytes, sent, reason: 'the worker still waits');
      proxy.releaseReplies();
      expect(await next, isTrue);
    });
  });

  group('streamFile', () {
    late Smb2Pool pool;
    setUp(() async => pool = await connectPool(workers: 1));
    tearDown(() => pool.disconnect());

    test('cancelling the subscription stops the reads', () async {
      final w = poolWorkers(pool).single;
      final first = Completer<void>();
      final sub = pool.streamFile(seedFile, chunkSize: 64 * 1024).listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      final watch = Stopwatch()..start();
      await sub.cancel();
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      // The close is not awaited by the cancel: a pipelined worker sends it
      // after the reads still in flight come back.
      await eventually(() async => await w.handleCount() == 0);
      // On a pipelined worker the close itself is async: the file is gone
      // from the worker's table before its reply.
      await eventually(() async => w.load == 0);
    });

    test(
      'a token cancelled while the listener is paused ends the stream',
      () async {
        final w = poolWorkers(pool).single;
        final token = Smb2CancelToken();
        final chunks = <int>[];
        final done = Completer<Object?>();
        late StreamSubscription<Uint8List> sub;
        sub = pool
            .streamFile(seedFile, chunkSize: 64 * 1024, cancelToken: token)
            .listen(
              (c) {
                chunks.add(c.length);
                if (chunks.length == 1) sub.pause();
              },
              onError: (Object e) {
                if (!done.isCompleted) done.complete(e);
              },
              onDone: () {
                if (!done.isCompleted) done.complete(null);
              },
            );
        await eventually(() => chunks.isNotEmpty);
        token.cancel();
        // The handle closes while the listener is still paused.
        await eventually(() => w.load == 0);
        await w.handleCount();
        expect(await w.handleCount(), 0);
        sub.resume();
        final end = await done.future;
        expect(
          end,
          isA<Smb2Exception>().having(
            (e) => e.isCancelled,
            'isCancelled',
            true,
          ),
        );
        expect(chunks.length, 1);
        await sub.cancel();
      },
    );

    test(
      'a cancelled subscription ends quietly when the read ahead fails',
      () async {
        final errors = <Object>[];
        await runZonedGuarded(() async {
          final first = Completer<void>();
          final sub = pool.streamFile(seedFile, chunkSize: 64 * 1024).listen((
            _,
          ) {
            if (!first.isCompleted) first.complete();
          });
          await first.future;
          // The read ahead in flight fails with the worker.
          poolWorkers(pool).single.killForTest();
          await sub.cancel();
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }, (e, _) => errors.add(e));
        expect(errors, isEmpty);
      },
    );
  });

  group('watch', () {
    test('cancelling while the server hangs stops the watch', () async {
      final direct = await connectPool(workers: 1);
      final p = await connectPool(workers: 1, host: proxy.host);
      try {
        final events = StreamIterator(p.watch(scratch.dir));
        final writer = Timer.periodic(
          const Duration(milliseconds: 300),
          (_) => direct.writeFile(scratch.path('hang'), pattern(1)).ignore(),
        );
        try {
          await collect(events, (got) => got.isNotEmpty);
        } finally {
          writer.cancel();
        }
        proxy.freeze();
        final clock = Stopwatch()..start();
        await events.cancel();
        // The requests in flight time out, the isolate is not killed.
        expect(clock.elapsed, lessThan(const Duration(seconds: 25)));
      } finally {
        proxy.thaw();
        await p.disconnect();
        await direct.disconnect();
      }
    });

    test('a dropped connection reconnects and reports an overflow', () async {
      final direct = await connectPool(workers: 1);
      final p = await connectPool(workers: 1, host: proxy.host);
      final dir = scratch.path('pw_drop');
      await direct.mkdir(dir);
      final events = StreamIterator(p.watch(dir));
      try {
        final writer = Timer.periodic(
          const Duration(milliseconds: 300),
          (_) => direct.writeFile('$dir/ping', pattern(1)).ignore(),
        );
        try {
          await collect(events, (got) => got.isNotEmpty);
        } finally {
          writer.cancel();
        }
        // The other connection is faster than the new one of the watch: the
        // overflow must not come before the server has its request.
        proxy
          ..requestDelay = const Duration(milliseconds: 200)
          ..drop();
        final got = await collect(
          events,
          (got) => got.any((e) => e.action == Smb2ChangeAction.overflow),
        );
        expect(got.last, Smb2ChangeEvent(Smb2ChangeAction.overflow, dir));
        // And it watches again.
        await direct.writeFile('$dir/after', pattern(1));
        final later = await collect(
          events,
          (got) => got.any((e) => e.path == '$dir/after'),
        );
        expect(later.map((e) => e.path), contains('$dir/after'));
      } finally {
        await events.cancel();
        await p.disconnect();
        await direct.disconnect();
      }
    });
  });
}

/// [_withClient] in an isolate, from a scope that captures nothing else.
Future<int> _isolated(
  String host,
  SendPort requests,
  int timeout,
  int Function(Smb2Client client, void Function() failLine) body,
) => Isolate.run(() => _withClient(host, requests, timeout, body));

/// Connects a client to [host], runs [body] on it and disconnects it. Its
/// `failLine` asks the test, through [requests], to kill the line, and
/// waits until it has: the isolate runs no event loop meanwhile.
int _withClient(
  String host,
  SendPort requests,
  int timeout,
  int Function(Smb2Client client, void Function() failLine) body,
) {
  final client = Smb2Client()
    ..connect(
      host: host,
      share: server.share,
      user: server.user,
      password: server.password,
      timeout: Duration(seconds: timeout),
    );
  final dir = Directory.systemTemp.createTempSync('dart_smb2_test');
  try {
    return body(client, () {
      final done = File('${dir.path}/done');
      requests.send(done.path);
      while (!done.existsSync()) {
        sleep(const Duration(milliseconds: 10));
      }
      sleep(const Duration(milliseconds: 50));
    });
  } finally {
    client.disconnect();
    dir.deleteSync(recursive: true);
  }
}

int _statAfterLostClose(Smb2Client client, void Function() failLine) {
  final pipeline = Smb2Pipeline.of(client);
  final wake = WakeChannel.open();
  final handle = client.openFile(seedFile);
  failLine();
  client.closeHandle(handle);
  final clock = Stopwatch()..start();
  var done = false;
  pipeline.stat(seedFile, (_, _) => done = true);
  try {
    while (!done) {
      pipeline.service(wake.readFd, WakeChannel.pollEvents, 1000);
    }
  } on Smb2Exception catch (e) {
    if (e.type != Smb2ErrorType.connection) rethrow;
  }
  wake.close();
  return clock.elapsedMilliseconds;
}

int _disconnectWithHandles(Smb2Client client, void Function() failLine) {
  for (var i = 0; i < 6; i++) {
    client.openFile(seedFile);
  }
  failLine();
  final clock = Stopwatch()..start();
  client.disconnect();
  return clock.elapsedMilliseconds;
}

int _dropWithWatch(Smb2Client client, void Function() failLine) {
  final watcher = client.watch('');
  client.openFile(seedFile);
  failLine();
  final clock = Stopwatch()..start();
  dropConnection(client);
  final ms = clock.elapsedMilliseconds;
  if (!watcher.isClosed || client.isConnected) return 1 << 30;
  return ms;
}
