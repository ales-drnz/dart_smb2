// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// What a pool does after a line that dropped at a bad moment, a login that
/// failed for a while, a source that stalls and a name at the server's
/// limit.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('recovery');

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);

  group('a line lost under a close', () {
    for (final seal in [false, true]) {
      test('is noticed by the next call (seal: $seal)', () async {
        final proxy = await TcpProxy.start();
        addTearDown(proxy.close);
        final pool = await Smb2Pool.connect(
          host: proxy.host,
          share: server.share,
          user: server.user,
          password: server.password,
          workers: 2,
          interactiveWorkers: 0,
          idleCheck: Duration.zero,
          seal: seal,
          pipelined: pipelinedRun,
          timeout: const Duration(seconds: 5),
        );
        addTearDown(pool.disconnect);
        final handles = [
          for (var i = 0; i < 2; i++) await pool.openFile(seedFile),
        ];
        proxy.drop();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await Future.wait(handles.map(pool.closeHandle));
        for (var i = 0; i < 4; i++) {
          expect(await pool.readFileRange(seedFile, length: 10), hasLength(10));
        }
      });
    }
  });

  test(
    'a server that restarts under a pool is found again',
    () async {
      final pool = await connectPool();
      addTearDown(pool.disconnect);
      final path = scratch.path('across_a_restart');
      await pool.writeFile(path, pattern(5000, 2));
      final h = await pool.openFile(path);
      expect(
        await pool.readFromHandle(h, length: 10),
        pattern(5000, 2).sublist(0, 10),
      );
      await _restartServer();
      // Samba needs a moment to serve its shares again: it may refuse the
      // share before that.
      await eventually(() async {
        try {
          return (await pool.stat(path)).size == 5000;
        } on Smb2Exception {
          return false;
        }
      }, limit: const Duration(seconds: 30));
      // The file open across it is opened again.
      expect(
        await pool.readFromHandle(h, offset: 10, length: 10),
        pattern(5000, 2).sublist(10, 20),
      );
      await pool.closeHandle(h);
      expect(
        await Future.wait([for (var i = 0; i < 8; i++) pool.readFile(path)]),
        everyElement(pattern(5000, 2)),
      );
    },
    tags: 'samba-only',
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('a client whose line dropped connects again', () async {
    final client = connectClient();
    addTearDown(client.disconnect);
    final path = scratch.path('same_client');
    client.writeFile(path, pattern(100));
    final h = client.openFile(path);
    await _restartServer();
    expect(
      () => client.readFromHandle(h, length: 10),
      throwsA(
        isA<Smb2Exception>().having(
          (e) => e.isNetworkFailure,
          'isNetworkFailure',
          isTrue,
        ),
      ),
    );
    await eventually(() {
      try {
        client.connect(
          host: server.host,
          share: server.share,
          user: server.user,
          password: server.password,
        );
        return true;
      } on Smb2Exception {
        return false;
      }
    }, limit: const Duration(seconds: 30));
    expect(client.readFile(path), pattern(100));
    // The handle went with the old connection.
    expect(
      () => client.readFromHandle(h, length: 10),
      throwsType(Smb2ErrorType.state),
    );
  }, tags: 'samba-only');

  test('an echo answered late leaves an encrypted connection up', () async {
    final proxy = await TcpProxy.start();
    addTearDown(proxy.close);
    final messages = ReceivePort();
    addTearDown(messages.close);
    // The client blocks its isolate: it says when it is connected.
    messages.listen((_) {
      proxy.holdReplies();
      Timer(const Duration(milliseconds: 5000), proxy.releaseReplies);
    });
    final outcome = await _lateEcho(proxy.host, messages.sendPort);
    expect(outcome, 'timeout, then a stat');
  });

  group('a file moved away while the line was down', () {
    for (final pipelined in [false, true]) {
      test('is not made again by its writer (pipelined: $pipelined)', () async {
        final proxy = await TcpProxy.start();
        addTearDown(proxy.close);
        final pool = await connectPool(
          host: proxy.host,
          workers: 1,
          timeout: const Duration(seconds: 5),
          pipelined: pipelined,
        );
        addTearDown(pool.disconnect);
        final other = await connectPool(workers: 1);
        addTearDown(other.disconnect);
        final path = scratch.path('moved_$pipelined');
        Stream<Uint8List> source() async* {
          yield pattern(1 << 20, 1);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          proxy.drop();
          await Future<void>.delayed(const Duration(milliseconds: 300));
          await other.rename(path, '$path.away');
          yield pattern(1 << 20, 2);
        }

        await expectLater(
          pool.streamWrite(path, source()),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.notFound,
            ),
          ),
        );
        expect(await other.exists(path), isFalse);
      });
    }
  });

  group('a login that fails for a while', () {
    tearDown(() => Worker.debugConnectFailure = null);

    Future<Smb2Pool> dropped(Smb2ErrorType type) async {
      final proxy = await TcpProxy.start();
      addTearDown(proxy.close);
      final pool = await connectPool(host: proxy.host);
      addTearDown(pool.disconnect);
      Worker.debugConnectFailure = Smb2Exception('for a while', type: type);
      proxy.drop();
      await expectLater(pool.stat(''), throwsA(isA<Smb2Exception>()));
      Worker.debugConnectFailure = null;
      return pool;
    }

    test('for a busy server is tried again', () async {
      final pool = await dropped(Smb2ErrorType.inUse);
      expect(await pool.checkConnections(), isTrue);
      expect((await pool.stat('')).isDirectory, isTrue);
    });

    test('for a password is not', () async {
      final pool = await dropped(Smb2ErrorType.auth);
      expect(await pool.checkConnections(), isFalse);
      await expectLater(pool.stat(''), throwsA(isA<Smb2Exception>()));
    });
  });

  test('streamWrite cancelled while its source stalls ends at once', () async {
    final pool = await connectPool();
    addTearDown(pool.disconnect);
    final token = Smb2CancelToken();
    final source = StreamController<Uint8List>();
    addTearDown(source.close);
    var stopped = false;
    source.onCancel = () => stopped = true;
    final path = scratch.path('stalled');
    final write = pool.streamWrite(path, source.stream, cancelToken: token);
    source.add(Uint8List(1000));
    Timer(const Duration(milliseconds: 300), token.cancel);
    await expectLater(
      write.timeout(const Duration(seconds: 3)),
      throwsA(
        isA<Smb2Exception>().having((e) => e.isCancelled, 'cancelled', isTrue),
      ),
    );
    expect(stopped, isTrue);
  });

  test('streamWrite that fails has ended its source', () async {
    final pool = await connectPool();
    addTearDown(pool.disconnect);
    var cleaned = false;
    Stream<Uint8List> source() async* {
      try {
        while (true) {
          yield Uint8List(1000);
        }
      } finally {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        cleaned = true;
      }
    }

    await expectLater(
      pool.streamWrite(
        scratch.path('failed'),
        source(),
        onProgress: (_, _) => throw StateError('stop'),
      ),
      throwsStateError,
    );
    expect(cleaned, isTrue);
  });

  // 255 bytes is what most file systems take for a name.
  for (final name in ['n' * 255, '${'è' * 127}n', '${'🎵' * 63}abc']) {
    final what = '${name.length} units of ${name.substring(0, 2)}';
    test('a name at the limit goes through temporary files ($what)', () async {
      final pool = await connectPool();
      addTearDown(pool.disconnect);
      final local = await Directory.systemTemp.createTemp('dart_smb2_long');
      addTearDown(() => local.delete(recursive: true));
      final data = pattern((2 << 20) + 1, 3);
      final source = File('${local.path}/src')..writeAsBytesSync(data);
      final dir = scratch.path('long_${name.runes.first}');
      await pool.mkdir(dir);
      final path = '$dir/$name';
      await pool.uploadFile(source.path, path);
      expect(await pool.readFile(path), data);
      await pool.mkdir('${dir}_copy');
      await pool.copy(path, '${dir}_copy/$name');
      await pool.writeFile(path, Uint8List(9));
      await pool.copyTree(dir, '${dir}_tree');
      expect((await pool.stat('${dir}_tree/$name')).size, 9);
      final target = '${local.path}/$name';
      expect(
        await pool.downloadToFile('${dir}_copy/$name', target),
        data.length,
      );
      expect(File(target).readAsBytesSync(), data);
      for (final d in [dir, '${dir}_copy', '${dir}_tree']) {
        expect([for (final e in await pool.listDirectory(d)) e.name], [name]);
      }
    });
  }
}

/// Restarts the Samba container: every connection to it drops.
Future<void> _restartServer() async {
  final done = await Process.run('docker', ['restart', containerName]);
  expect(done.exitCode, 0, reason: '${done.stderr}');
}

/// Connects an encrypted [Smb2Client] to [host], says so on [connected],
/// lets an echo time out and, once its reply has come, makes a stat.
Future<String> _lateEcho(String host, SendPort connected) {
  final share = server.share, user = server.user, password = server.password;
  return Isolate.run(() {
    final client = Smb2Client()
      ..connect(
        host: host,
        share: share,
        user: user,
        password: password,
        seal: true,
        timeout: const Duration(seconds: 2),
      );
    try {
      connected.send(null);
      sleep(const Duration(milliseconds: 300));
      try {
        client.echo();
        return 'an answer in time';
      } on Smb2Exception catch (e) {
        if (e.type != Smb2ErrorType.timeout) return '$e';
      }
      sleep(const Duration(seconds: 4));
      try {
        client.stat('');
        return 'timeout, then a stat';
      } on Smb2Exception catch (e) {
        return 'timeout, then $e';
      }
    } finally {
      client.disconnect();
    }
  });
}
