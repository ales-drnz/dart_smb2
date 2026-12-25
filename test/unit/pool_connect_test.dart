// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The ways a pool fails to connect, without an SMB server: a port that
/// refuses, one that never answers, one that hangs up, and workers that
/// crash, hang or are refused. Whatever the failure, connect reports it
/// and leaves no worker behind.
library;

import 'dart:async';
import 'dart:io';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the spawn hooks are package-internal
import 'package:dart_smb2/src/pool/worker.dart';
import 'package:test/test.dart';

import '../_helpers/helpers.dart';

/// A loopback port nothing listens on.
Future<int> closedPort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

Future<Smb2Pool> connectTo(
  String host, {
  int workers = 2,
  int interactiveWorkers = 0,
  bool pipelined = false,
  Duration timeout = const Duration(seconds: 5),
}) => Smb2Pool.connect(
  host: host,
  share: 'share',
  user: 'user',
  password: 'password',
  workers: workers,
  interactiveWorkers: interactiveWorkers,
  pipelined: pipelined,
  timeout: timeout,
);

/// Fails with an [Smb2Exception] that [check] accepts.
Matcher failsWith(bool Function(Smb2Exception) check, String what) =>
    throwsA(isA<Smb2Exception>().having(check, what, isTrue));

void main() {
  late int alive;
  setUp(() => alive = Worker.debugAlive);
  tearDown(() async {
    Worker.debugConnectFailure = null;
    Worker.debugExitBeforeConnect = false;
    Worker.debugNeverReady = false;
    Worker.debugSpawnMargin = const Duration(seconds: 15);
    // Nothing a test started outlives it.
    await eventually(() => Worker.debugAlive == alive);
  });

  group('the arguments', () {
    test('a pool needs a worker', () async {
      await expectLater(
        connectTo('127.0.0.1', workers: 0),
        throwsType(Smb2ErrorType.invalidParam),
      );
    });

    test('interactiveWorkers stays under workers', () async {
      for (final (workers, interactive) in [(2, 2), (2, 3), (1, -1)]) {
        await expectLater(
          connectTo(
            '127.0.0.1',
            workers: workers,
            interactiveWorkers: interactive,
          ),
          throwsType(Smb2ErrorType.invalidParam),
          reason: '$workers workers, $interactive interactive',
        );
      }
    });

    test('idleCheck is off or at least a second', () async {
      final spawns = Worker.debugSpawns;
      for (final idle in [
        const Duration(microseconds: 1),
        const Duration(milliseconds: 999),
      ]) {
        await expectLater(
          Smb2Pool.connect(host: '127.0.0.1:9', share: 's', idleCheck: idle),
          throwsType(Smb2ErrorType.invalidParam),
          reason: '$idle',
        );
      }
      expect(Worker.debugSpawns, spawns);
    });

    test('nothing is spawned for invalid arguments', () async {
      final spawns = Worker.debugSpawns;
      await connectTo(
        '127.0.0.1',
        workers: 0,
      ).then<void>((_) {}, onError: (Object _) {});
      expect(Worker.debugSpawns, spawns);
    });
  });

  for (final pipelined in [false, true]) {
    group(pipelined ? 'pipelined workers' : 'workers', () {
      test('a refused port is a network failure', () async {
        final port = await closedPort();
        await expectLater(
          connectTo('127.0.0.1:$port', pipelined: pipelined),
          failsWith((e) => e.isNetworkFailure, 'isNetworkFailure'),
        );
      });

      test('a server that hangs up is a network failure', () async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((s) => s.destroy());
        try {
          await expectLater(
            connectTo('127.0.0.1:${server.port}', pipelined: pipelined),
            failsWith((e) => e.isNetworkFailure, 'isNetworkFailure'),
          );
        } finally {
          await server.close();
        }
      });

      test('a server that never answers fails within the timeout', () async {
        final held = <Socket>[];
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((s) {
          held.add(s);
          s.listen((_) {}, onError: (Object _) {});
        });
        try {
          final watch = Stopwatch()..start();
          await expectLater(
            connectTo(
              '127.0.0.1:${server.port}',
              pipelined: pipelined,
              timeout: const Duration(seconds: 1),
            ),
            throwsA(isA<Smb2Exception>()),
          );
          // libsmb2 counts whole seconds: 1 s, and the poll's own second.
          expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        } finally {
          for (final s in held) {
            s.destroy();
          }
          await server.close();
        }
      });
    });
  }

  group('the workers', () {
    test("a refused connect reports the worker's own error", () async {
      const refused = Smb2Exception(
        'Refused for the test',
        type: Smb2ErrorType.auth,
      );
      Worker.debugConnectFailure = refused;
      final spawns = Worker.debugSpawns;
      await expectLater(
        connectTo('127.0.0.1', workers: 3),
        throwsA(same(refused)),
      );
      // One login, so a wrong password counts once, and no worker is left.
      expect(Worker.debugSpawns, spawns + 1);
    });

    test(
      'a worker that exits before connecting is a connection error',
      () async {
        Worker.debugExitBeforeConnect = true;
        await expectLater(
          connectTo('127.0.0.1'),
          throwsType(Smb2ErrorType.connection),
        );
      },
    );

    test('a worker that never answers times out', () async {
      Worker.debugNeverReady = true;
      Worker.debugSpawnMargin = const Duration(milliseconds: 200);
      final watch = Stopwatch()..start();
      await expectLater(
        connectTo('127.0.0.1', timeout: const Duration(milliseconds: 300)),
        throwsType(Smb2ErrorType.timeout),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });
  });

  group('listSharesOn', () {
    test('a refused port is a network failure', () async {
      final port = await closedPort();
      await expectLater(
        Smb2Pool.listSharesOn(host: '127.0.0.1:$port'),
        failsWith((e) => e.isNetworkFailure, 'isNetworkFailure'),
      );
    });
  });
}
