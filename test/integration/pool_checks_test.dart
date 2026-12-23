// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// What a pool does to find a dead line before a call meets it, and how long
/// it waits on one: the idle check, `checkConnections`, `connectTimeout` and
/// the closes nobody waits for.
@Tags(['integration'])
library;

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
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('checks');
  late TcpProxy proxy;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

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
