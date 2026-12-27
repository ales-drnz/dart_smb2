// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Transfers and connections that outlive the network: reads that go on
/// after an outage, in the file they began with; what a refused login or a
/// missing share costs; and an app that goes to the background and back.
@Tags(['integration'])
@Timeout(Duration(minutes: 3))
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

const _mib = 1024 * 1024;

/// Why a test that replaces an open file is skipped, null where it runs.
final String? noReplace = server.kind == ServerKind.windows
    ? 'Windows replaces no file that is open'
    : null;

/// Byte [i] of the files of [_patterned].
int _byteAt(int i) => (i * 31 + (i >> 12) * 7) & 0xFF;

Uint8List _patterned(int length) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = _byteAt(i);
  }
  return bytes;
}

/// Whether [bytes] are those of a [_patterned] file from [offset] on.
bool _isAt(Uint8List bytes, int offset) {
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] != _byteAt(offset + i)) return false;
  }
  return true;
}

/// A server in front of the real one, which `refuses` may refuse (the
/// n-th, from 1) or `after` have wait before it goes through, and whose
/// replies `onReply` sees.
Future<ServerSocket> _front({
  bool Function(int n)? refuses,
  Duration Function(int n)? after,
  void Function(Uint8List reply)? onReply,
}) async {
  var n = 0;
  final front = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  front.listen((client) async {
    n++;
    if (refuses?.call(n) ?? false) return client.destroy();
    if (after?.call(n) case final wait?) {
      client.done.ignore();
      final asked = StreamController<Uint8List>();
      client.listen(asked.add, onDone: asked.close, onError: (_) {});
      await Future<void>.delayed(wait);
      final up = await Socket.connect('127.0.0.1', server.port);
      up.done.ignore();
      asked.stream.listen(up.add, onDone: up.destroy);
      up.listen(client.add, onDone: client.destroy, onError: (_) {});
      return;
    }
    final up = await Socket.connect('127.0.0.1', server.port);
    client.done.ignore();
    up.done.ignore();
    client.listen(up.add, onDone: up.destroy, onError: (_) => up.destroy());
    up.listen(
      (reply) {
        onReply?.call(reply);
        client.add(reply);
      },
      onDone: client.destroy,
      onError: (_) => client.destroy(),
    );
  });
  return front;
}

int _plus(int a, int b) => a + b;

/// The inode of the file at [path] on this machine.
Future<String> _inodeOf(String path) async =>
    (await Process.run('stat', ['-c', '%i', path])).stdout as String;

void main() {
  final scratch = Scratch('survive');
  late TcpProxy proxy;
  late Directory local;
  setUpAll(() {
    scratch.create();
    local = Directory.systemTemp.createTempSync('dart_smb2_survive');
  });
  tearDownAll(() {
    scratch.delete();
    local.deleteSync(recursive: true);
  });
  proxyPerTest((p) => proxy = p);

  /// Puts a new file with [bytes] in the place of [name], in one step.
  void replace(String name, Uint8List bytes) {
    final part = File(hostPath(scratch.path('$name.new')))
      ..writeAsBytesSync(bytes);
    part.renameSync(hostPath(scratch.path(name)));
  }

  Uint8List filled(int length, int byte) =>
      Uint8List(length)..fillRange(0, length, byte);

  /// Refuses every connection for [time] from now.
  void outage(Duration time, [TcpProxy? of]) {
    final cut = of ?? proxy;
    cut
      ..mode = ProxyMode.refuse
      ..drop();
    Timer(time, () => cut.mode = ProxyMode.forward);
  }

  group('a file replaced while it is read', () {
    for (final (what, size) in [
      ('of the same size', 32 * _mib),
      ('that is larger', 40 * _mib),
    ]) {
      test('ends a download with an error, by one $what', () async {
        final name = 'download_$size';
        replace(name, filled(32 * _mib, 0x41));
        final p = await connectPool(workers: 1, host: proxy.host);
        addTearDown(p.disconnect);
        final out = File('${local.path}/$name');
        var done = false;
        await expectLater(
          p.downloadToFile(
            scratch.path(name),
            out.path,
            onProgress: (received, _) {
              if (done || received < 8 * _mib) return;
              done = true;
              replace(name, filled(size, 0x42));
              proxy.drop();
            },
          ),
          throwsType(Smb2ErrorType.io),
        );
        expect(out.existsSync(), isFalse);
      });

      test('ends a stream with an error, by one $what', () async {
        final name = 'stream_$size';
        replace(name, filled(32 * _mib, 0x41));
        final p = await connectPool(workers: 1, host: proxy.host);
        addTearDown(p.disconnect);
        var done = false;
        final others = <int>{};
        await expectLater(() async {
          await for (final chunk in p.streamFile(scratch.path(name))) {
            others.addAll(chunk.where((b) => b != 0x41).take(1));
            if (done) continue;
            done = true;
            replace(name, filled(size, 0x42));
            proxy.drop();
          }
        }(), throwsType(Smb2ErrorType.io));
        expect(others, isEmpty, reason: 'nothing of the new file');
      }, skip: noReplace);
    }

    test('ends a read with an error, by one with the id of the old', () async {
      final path = hostPath(scratch.path('again'));
      File(path).writeAsBytesSync(filled(4096, 0x41));
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final handle = await p.openFile(scratch.path('again'));
      proxy.drop();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      // ext4 gives the inode of the file just deleted to the next one.
      final id = await _inodeOf(path);
      File(path).deleteSync();
      File(path).writeAsBytesSync(filled(4096, 0x42));
      if (await _inodeOf(path) != id) return markTestSkipped('another inode');
      await expectLater(handle.read(length: 16), throwsType(Smb2ErrorType.io));
      await handle.close();
    }, skip: noReplace);

    test('is not one that is written over as it is read', () async {
      // Made here, not by Samba, which makes up when it was created.
      final path = hostPath(scratch.path('filling'));
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      File(path).writeAsBytesSync(filled(4096, 0x41));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      File(path).writeAsBytesSync(filled(4096, 0x41), mode: FileMode.append);
      final handle = await p.openFile(scratch.path('filling'));
      expect(await handle.read(length: 16), hasLength(16));
      File(path).writeAsBytesSync(filled(4096, 0x41), mode: FileMode.append);
      proxy.drop();
      expect(await handle.read(length: 12288), hasLength(12288));
      proxy.drop();
      expect(await handle.read(length: 16), hasLength(16));
      await handle.close();
    });

    test('fails the calls on a handle that writes too', () async {
      replace('written', filled(4096, 0x41));
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final h = await p.openFileWrite(scratch.path('written'));
      await h.write(filled(16, 0x43));
      replace('written', filled(4096, 0x42));
      proxy.drop();
      await expectLater(
        h.write(filled(16, 0x43), offset: 16),
        throwsType(Smb2ErrorType.io),
      );
      await h.close();
      expect(
        File(hostPath(scratch.path('written'))).readAsBytesSync(),
        everyElement(0x42),
      );
    }, skip: noReplace);

    test('is not one that has only grown', () async {
      replace('grown', filled(4096, 0x41));
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final h = await p.openFile(scratch.path('grown'));
      File(
        hostPath(scratch.path('grown')),
      ).writeAsBytesSync(filled(4096, 0x42), mode: FileMode.append);
      proxy.drop();
      expect(await h.read(length: 8192), hasLength(8192));
      await h.close();
    });
  });

  group('reads go on', () {
    late Uint8List content;
    setUpAll(() {
      content = _patterned(32 * _mib);
      File(hostPath(scratch.path('long'))).writeAsBytesSync(content);
    });

    test('on another worker when their own cannot reconnect', () async {
      final p = await connectPool(workers: 3);
      addTearDown(p.disconnect);
      final h = await p.openFile(seedFile);
      final workers = poolWorkers(p);
      final counts = [for (final w in workers) await w.handleCount()];
      Worker.debugConnectFailure = const Smb2Exception(
        'Refused for the test',
        type: Smb2ErrorType.auth,
      );
      addTearDown(() => Worker.debugConnectFailure = null);
      await workers[counts.indexOf(1)].failNext(1);
      expect(await p.exists(seedFile), isTrue);
      final reads = await Future.wait([
        for (var i = 0; i < 4; i++) h.read(offset: i * 16, length: 16),
      ]);
      expect(reads, everyElement(hasLength(16)));
      await h.close();
    });

    for (final seconds in [3, 12]) {
      final time = Duration(seconds: seconds);

      // Each with a proxy of its own, so that they wait at the same time.
      test('after $seconds s without network: a download, a stream and a '
          'handle', () async {
        Future<void> download(TcpProxy proxy) async {
          final p = await connectPool(host: proxy.host);
          addTearDown(p.disconnect);
          final out = File('${local.path}/long_$seconds');
          var cut = false;
          await p.downloadToFile(
            scratch.path('long'),
            out.path,
            onProgress: (received, _) {
              if (cut || received < 8 * _mib) return;
              cut = true;
              outage(time, proxy);
            },
          );
          expect(cut, isTrue);
          expect(out.lengthSync(), content.length);
          expect(_isAt(out.readAsBytesSync(), 0), isTrue);
        }

        Future<void> stream(TcpProxy proxy) async {
          final p = await connectPool(host: proxy.host);
          addTearDown(p.disconnect);
          var got = 0;
          await for (final chunk in p.streamFile(scratch.path('long'))) {
            if (got == 0) outage(time, proxy);
            expect(_isAt(chunk, got), isTrue);
            got += chunk.length;
          }
          expect(got, content.length);
        }

        Future<void> handle(TcpProxy proxy) async {
          final p = await connectPool(host: proxy.host);
          addTearDown(p.disconnect);
          final h = await p.openFile(scratch.path('long'));
          expect(_isAt(await h.read(length: _mib), 0), isTrue);
          outage(time, proxy);
          final parts = await Future.wait([
            for (var i = 1; i < 5; i++) h.read(offset: i * _mib, length: _mib),
          ]);
          for (final (i, part) in parts.indexed) {
            expect(part, hasLength(_mib));
            expect(_isAt(part, (i + 1) * _mib), isTrue);
          }
          await h.close();
        }

        await Future.wait([
          for (final (what, run) in [
            ('a download', download),
            ('a stream', stream),
            ('a handle', handle),
          ])
            () async {
              final own = await TcpProxy.start();
              addTearDown(own.close);
              try {
                await run(own);
              } on Object catch (e, s) {
                Error.throwWithStackTrace('$what: $e', s);
              }
            }(),
        ]);
      });
    }

    test('until resumeWithin has passed, while a stat fails at once', () async {
      final p = await connectPool(
        host: proxy.host,
        resumeWithin: const Duration(seconds: 3),
      );
      addTearDown(p.disconnect);
      final h = await p.openFile(scratch.path('long'));
      outage(const Duration(seconds: 20));
      final watch = Stopwatch()..start();
      final read = expectLater(
        h.read(length: 16),
        throwsType(Smb2ErrorType.connection),
      );
      await expectLater(p.stat(seedFile), throwsA(isA<Smb2Exception>()));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      await read;
      expect(watch.elapsed, greaterThan(const Duration(milliseconds: 1900)));
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
      await h.close();
    });

    test('not with a resumeWithin of zero', () async {
      final p = await connectPool(
        host: proxy.host,
        resumeWithin: Duration.zero,
      );
      addTearDown(p.disconnect);
      final h = await p.openFile(scratch.path('long'));
      outage(const Duration(seconds: 5));
      final watch = Stopwatch()..start();
      await expectLater(h.read(length: 16), throwsA(isA<Smb2Exception>()));
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      await h.close();
    });

    test('until they are cancelled, or the pool closes', () async {
      final p = await connectPool(host: proxy.host);
      final h = await p.openFile(scratch.path('long'));
      final other = await p.openFile(scratch.path('long'));
      outage(const Duration(seconds: 20));
      final token = Smb2CancelToken();
      final watch = Stopwatch()..start();
      final cancelled = expectLater(
        h.read(length: 16, cancelToken: token),
        throwsType(Smb2ErrorType.cancelled),
      );
      final closed = expectLater(
        other.read(length: 16),
        throwsA(isA<Smb2Exception>()),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      token.cancel();
      await cancelled;
      await p.disconnect();
      await closed;
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('through seeks, with the line cut in the middle', () async {
      final p = await connectPool(workers: 3, host: proxy.host);
      addTearDown(p.disconnect);
      final random = Random(7);
      final h = await p.openFile(scratch.path('long'));
      for (var i = 0; i < 24; i++) {
        // A player that seeks: leaves the stream, starts one elsewhere, and
        // reads a header through its handle.
        final at = random.nextInt(content.length - 2 * _mib);
        var got = 0;
        final want = (1 + random.nextInt(6)) * _mib;
        await for (final chunk in p.streamFile(
          scratch.path('long'),
          start: at,
        )) {
          expect(_isAt(chunk, at + got), isTrue);
          got += chunk.length;
          if (i % 3 == 0 && got == chunk.length) proxy.drop();
          if (got >= want) break;
        }
        expect(got, greaterThanOrEqualTo(min(want, content.length - at)));
        final header = await h.read(offset: at, length: 64 * 1024);
        expect(header, hasLength(64 * 1024));
        expect(_isAt(header, at), isTrue);
      }
      await h.close();
      await eventually(() async {
        try {
          final counts = [
            for (final w in poolWorkers(p)) await w.handleCount(),
          ];
          return counts.every((n) => n == 0);
        } on Smb2Exception {
          // A worker whose line was cut has yet to come back.
          return false;
        }
      });
    });
  });

  for (final late in [1, 4]) {
    test('a handle that moves is open once, with $late reads behind', () async {
      final p = await connectPool(workers: 5);
      addTearDown(p.disconnect);
      Future<List<int>> open() async => [
        for (final w in poolWorkers(p))
          if (w.isUsable) await w.handleCount(),
      ];
      final handle = await p.openFile(seedFile);
      var own = 0;
      while (await poolWorkers(p)[own].handleCount() == 0) {
        own++;
      }
      Worker.debugConnectFailure = const Smb2Exception(
        'No network, for the test',
        type: Smb2ErrorType.connection,
      );
      addTearDown(() => Worker.debugConnectFailure = null);
      final worker = poolWorkers(p)[own];
      await worker.failNext(1);
      final first = handle.read(length: 16);
      while (worker.isUsable) {
        await Future<void>.delayed(Duration.zero);
      }
      final got = await Future.wait([
        first,
        for (var i = 0; i < late; i++) handle.read(offset: i, length: 16),
      ]);
      expect(got, everyElement(hasLength(16)));
      await eventually(() async => (await open()).fold(0, _plus) == 1);
      await handle.close();
      await eventually(() async => (await open()).fold(0, _plus) == 0);
    });
  }

  group('refusals', () {
    test('a share that is missing for a while is found again soon', () async {
      Future<void> available(bool yes) async {
        await inContainer([
          'sh',
          '-c',
          yes
              ? 'cat /etc/samba/smb.conf.bak > /etc/samba/smb.conf; '
                    'smbcontrol smbd reload-config'
              : 'cp /etc/samba/smb.conf /etc/samba/smb.conf.bak; '
                    r"sed -i 's/^\s*\["
                    '${server.share}'
                    r"\]/[away]/' /etc/samba/smb.conf; "
                    'smbcontrol smbd reload-config',
        ]);
        await Future<void>.delayed(const Duration(seconds: 1));
      }

      final p = await connectPool(workers: 5, host: proxy.host);
      addTearDown(p.disconnect);
      final h = await p.openFile(seedFile);
      await available(false);
      try {
        proxy.drop();
        await expectLater(p.stat(seedFile), throwsType(Smb2ErrorType.notFound));
        // A read waits for the share as for the network.
        final read = h.read(length: 16);
        await Future<void>.delayed(const Duration(seconds: 3));
        await available(true);
        final watch = Stopwatch()..start();
        expect(await read, hasLength(16));
        expect(await p.checkConnections(), isTrue);
        expect(await p.exists(seedFile), isTrue);
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      } finally {
        await available(true);
      }
    }, tags: 'samba-only');

    test('a wrong password costs one failed login', () async {
      var refused = 0;
      final front = await _front(
        onReply: (d) {
          for (var i = 0; i + 12 < d.length; i++) {
            // An SMB2 header with STATUS_LOGON_FAILURE.
            if (d[i] == 0xFE &&
                d[i + 1] == 0x53 &&
                d[i + 2] == 0x4D &&
                d[i + 3] == 0x42 &&
                d[i + 8] == 0x6D &&
                d[i + 11] == 0xC0) {
              refused++;
            }
          }
        },
      );
      addTearDown(front.close);
      await expectLater(
        Smb2Pool.connect(
          host: '127.0.0.1:${front.port}',
          share: server.share,
          user: server.user,
          password: 'wrong',
        ),
        throwsType(Smb2ErrorType.auth),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(refused, 1);
    });

    test('a server that takes fewer connections leaves the others', () async {
      final front = await _front(refuses: (n) => n > 2);
      addTearDown(front.close);
      final p = await connectPool(
        workers: 5,
        host: '127.0.0.1:${front.port}',
        joined: false,
      );
      addTearDown(p.disconnect);
      final got = await Future.wait([
        for (var i = 0; i < 6; i++) p.readFile(seedFile),
      ]);
      expect(got, everyElement(hasLength(seedSize)));
    });

    test('a login refused to the others is not tried by each call', () async {
      Worker.debugConnectFailure = const Smb2Exception(
        'Refused for the test',
        type: Smb2ErrorType.accessDenied,
      );
      Worker.debugConnectsLeft = 1;
      addTearDown(() {
        Worker.debugConnectFailure = null;
        Worker.debugConnectsLeft = 0;
      });
      final spawns = Worker.debugSpawns;
      final p = await connectPool(workers: 4);
      addTearDown(p.disconnect);
      expect(Worker.debugSpawns, spawns + 4);
      expect(await p.checkConnections(), isTrue);
      final stats = await Future.wait([
        for (var i = 0; i < 20; i++) p.stat(seedFile),
      ]);
      expect(stats, hasLength(20));
      // Its one line drops and comes back, without the others.
      Worker.debugConnectsLeft = 1;
      await poolWorkers(p).firstWhere((w) => w.isUsable).failNext(1);
      expect((await p.stat(seedFile)).size, seedSize);
      expect(Worker.debugSpawns, spawns + 5);
    });
  });

  test('connections that the server drops do not count as lost', () async {
    // It lets the first two in.
    final front = await _front(refuses: (n) => n > 2);
    addTearDown(front.close);
    final p = await connectPool(workers: 5, host: '127.0.0.1:${front.port}');
    addTearDown(p.disconnect);
    expect(await p.checkConnections(), isTrue);
  });

  test('a server with no room for more still takes back a line', () async {
    Worker.debugConnectFailure = const Smb2Exception(
      'No room, for the test',
      type: Smb2ErrorType.accessDenied,
    );
    Worker.debugConnectsLeft = 1;
    final retry = Smb2Pool.debugRefusedRetry;
    Smb2Pool.debugRefusedRetry = const Duration(seconds: 2);
    addTearDown(() {
      Worker.debugConnectFailure = null;
      Worker.debugConnectsLeft = 0;
      Smb2Pool.debugRefusedRetry = retry;
    });
    final p = await connectPool(workers: 5);
    addTearDown(p.disconnect);
    final spawns = Worker.debugSpawns;
    // The others are tried again, one of them first, and refused.
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(Worker.debugSpawns - spawns, 1);
    // It has room for the line that drops.
    Worker.debugConnectsLeft = 1;
    await poolWorkers(p).firstWhere((w) => w.isUsable).failNext(1);
    expect((await p.stat(seedFile)).size, seedSize);
  });

  test('a refusal that ends has the whole pool back', () async {
    // The network goes before the others get in, then the server refuses
    // the one line that drops, and one of those that never got in.
    Worker.debugConnectFailure = const Smb2Exception(
      'No network, for the test',
      type: Smb2ErrorType.connection,
    );
    Worker.debugConnectsLeft = 1;
    final retry = Smb2Pool.debugRefusedRetry;
    Smb2Pool.debugRefusedRetry = const Duration(milliseconds: 500);
    addTearDown(() {
      Worker.debugConnectFailure = null;
      Worker.debugConnectsLeft = 0;
      Smb2Pool.debugRefusedRetry = retry;
    });
    final p = await connectPool(workers: 4, interactiveWorkers: 1);
    addTearDown(p.disconnect);
    Worker.debugConnectFailure = const Smb2Exception(
      'Refused for the test',
      type: Smb2ErrorType.accessDenied,
    );
    await poolWorkers(p).firstWhere((w) => w.isUsable).failNext(1);
    await expectLater(p.stat(seedFile), throwsType(Smb2ErrorType.accessDenied));
    await Future<void>.delayed(const Duration(seconds: 2));
    Worker.debugConnectFailure = null;
    await Future<void>.delayed(const Duration(seconds: 2));
    expect((await p.stat(seedFile)).size, seedSize);
    await poolJoined(p);
    expect(poolWorkers(p).where((w) => w.isUsable), hasLength(4));
  });

  group('calls made as soon as the pool has connected', () {
    test('share the workers that are about to join', () async {
      final front = await _front(
        after: (n) => Duration(milliseconds: n == 1 ? 0 : 150),
      );
      addTearDown(front.close);
      final p = await connectPool(
        workers: 4,
        host: '127.0.0.1:${front.port}',
        joined: false,
        pipelined: false,
      );
      addTearDown(p.disconnect);
      // The one connection is slow to answer.
      poolWorkers(p).firstWhere((w) => w.isUsable).busy(300);
      final got = await Future.wait([
        for (var i = 0; i < 40; i++) p.readFile(seedFile),
      ]);
      expect(got, everyElement(hasLength(seedSize)));
      await poolJoined(p);
      final served = [for (final w in poolWorkers(p)) await w.fileCompounds()];
      expect(served, everyElement(greaterThan(3)));
    });

    test('do not wait behind a long write', () async {
      final front = await _front(
        after: (n) => Duration(milliseconds: n == 1 ? 0 : 100),
      );
      addTearDown(front.close);
      final p = await connectPool(
        workers: 4,
        host: '127.0.0.1:${front.port}',
        joined: false,
      );
      addTearDown(p.disconnect);
      final order = <String>[];
      // Long enough on any machine: the stat is not to wait for its end.
      final write = p
          .writeFile(scratch.path('long'), Uint8List(256 * _mib))
          .then((_) => order.add('write'));
      await p.stat(seedFile);
      order.add('stat');
      await write;
      expect(order, ['stat', 'write']);
      expect(poolWorkers(p).where((w) => w.isUsable).length, greaterThan(1));
    });

    test('do not wait for them when they are few', () async {
      final front = await _front(
        after: (n) => Duration(milliseconds: n == 1 ? 0 : 1500),
      );
      addTearDown(front.close);
      final p = await connectPool(
        workers: 4,
        host: '127.0.0.1:${front.port}',
        joined: false,
      );
      addTearDown(p.disconnect);
      final watch = Stopwatch()..start();
      await Future.wait([for (var i = 0; i < 5; i++) p.stat(seedFile)]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });
  });

  test('a password refused after an outage costs one failed login', () async {
    // The first worker gets in, and the network goes before the others do.
    Worker.debugConnectFailure = const Smb2Exception(
      'No network, for the test',
      type: Smb2ErrorType.connection,
    );
    Worker.debugConnectsLeft = 1;
    addTearDown(() {
      Worker.debugConnectFailure = null;
      Worker.debugConnectsLeft = 0;
    });
    final p = await connectPool(workers: 5);
    addTearDown(p.disconnect);
    Worker.debugConnectFailure = const Smb2Exception(
      'Refused for the test',
      type: Smb2ErrorType.auth,
      ntStatus: 0xC000006D,
    );
    final spawns = Worker.debugSpawns;
    await Future<void>.delayed(const Duration(seconds: 6));
    expect(Worker.debugSpawns - spawns, 1);
  });

  test('a rename waits a moment for a file the pool has just closed', () async {
    final p = await connectPool();
    addTearDown(p.disconnect);
    final other = connectClient();
    addTearDown(other.disconnect);
    final path = scratch.path('let_go');
    await p.writeFile(path, filled(4096, 1));
    // As a server that is not done with the last read when it answers the
    // close: this handle keeps the file a little longer than the pool's.
    final kept = other.openFile(path);
    await p.closeHandle(await p.openFile(path));
    Timer(const Duration(milliseconds: 60), () => other.closeHandle(kept));
    await p.rename(path, '$path.moved');
    // Not when the pool had nothing to do with it.
    final held = other.openFile('$path.moved');
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final watch = Stopwatch()..start();
    await expectLater(
      p.rename('$path.moved', path),
      throwsType(Smb2ErrorType.inUse),
    );
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 200)));
    other.closeHandle(held);
  });

  group('an app in the background', () {
    /// As in pool_checks_test.dart: a silent line is given up after 1 s, not 5.
    void quickEcho() {
      debugProbeSeconds = 1;
      addTearDown(() => debugProbeSeconds = 5);
    }

    test('has its watch send nothing', () async {
      debugWatchEcho = const Duration(seconds: 1);
      addTearDown(() => debugWatchEcho = const Duration(seconds: 30));
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final events = <Smb2ChangeEvent>[];
      final sub = p.watch(scratch.dir).listen(events.add);
      await Future<void>.delayed(const Duration(seconds: 2));
      p.pauseChecks();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final sent = proxy.sentBytes;
      // Longer than an answer to the watch may take.
      await Future<void>.delayed(const Duration(seconds: 7));
      expect(proxy.sentBytes, sent);
      // It is still there, and hears of changes.
      await p.checkConnections();
      replace('noticed', filled(1, 1));
      await eventually(() => events.isNotEmpty);
      await sub.cancel();
    }, skip: noWatch);

    test('has its watch back at once with checkConnections', () async {
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final events = <Smb2ChangeEvent>[];
      final sub = p.watch(scratch.dir).listen(events.add);
      await Future<void>.delayed(const Duration(seconds: 2));
      proxy
        ..mode = ProxyMode.refuse
        ..drop();
      // Its next try is 8 seconds away by now.
      await Future<void>.delayed(const Duration(seconds: 9));
      events.clear();
      proxy.mode = ProxyMode.forward;
      final watch = Stopwatch()..start();
      await p.checkConnections();
      await eventually(() => events.isNotEmpty);
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(events.first.action, Smb2ChangeAction.overflow);
      await sub.cancel();
    }, skip: noWatch);

    for (final what in ['stat', 'download']) {
      test('has a $what on a dead line go on', () async {
        quickEcho();
        final p = await connectPool(workers: 1, host: proxy.host);
        addTearDown(p.disconnect);
        final Future<Object?> call;
        if (what == 'stat') {
          proxy.freeze();
          call = p.stat(seedFile);
          await eventually(() => poolWorkers(p).single.load == 1);
        } else {
          replace('dead', filled(32 * _mib, 0x41));
          final started = Completer<void>();
          call = p.downloadToFile(
            scratch.path('dead'),
            '${local.path}/dead',
            onProgress: (_, _) {
              if (started.isCompleted) return;
              proxy.freeze();
              started.complete();
            },
          );
          await started.future;
        }
        call.ignore();
        final watch = Stopwatch()..start();
        expect(await p.checkConnections(), isTrue);
        expect(await call, isNotNull);
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        proxy.thaw();
      });
    }

    test('has a read go on when the line dies after a first check', () async {
      quickEcho();
      proxy.replyRate = 96 * 1024;
      // A pipelined one keeps the line and does not send the call again: its
      // read is over before the first check is.
      final p = await connectPool(
        workers: 1,
        pipelined: false,
        host: proxy.host,
      );
      addTearDown(p.disconnect);
      replace('dying', filled(256 * 1024, 0x41));
      var done = false;
      final read = p
          .readFile(scratch.path('dying'))
          .whenComplete(() => done = true);
      read.ignore();
      // The line is slow, and the call is sent again.
      expect(await p.checkConnections(), isTrue);
      expect(done, isFalse, reason: 'the line dies during the read');
      proxy
        ..freeze()
        ..replyRate = null;
      final watch = Stopwatch()..start();
      expect(await p.checkConnections(), isTrue);
      expect(await read, hasLength(256 * 1024));
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
      proxy.thaw();
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('keeps a line that is only slow', () async {
      // 3 s for one request: the check hears nothing for its 1 s, and the
      // answer to its echo comes behind the rest, more than 1 s later.
      quickEcho();
      proxy.replyRate = 320 * 1024;
      final p = await connectPool(workers: 1, host: proxy.host);
      addTearDown(p.disconnect);
      final before = poolWorkers(p).single;
      replace('slow', filled(960 * 1024, 0x41));
      final read = p.readFile(scratch.path('slow'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await p.checkConnections(), isTrue);
      expect(await read, hasLength(960 * 1024));
      expect(poolWorkers(p).single, same(before));
    }, timeout: const Timeout(Duration(seconds: 90)));
  });

  test(
    'streamDirectory goes on past what it cannot read',
    () async {
      final root = Directory(hostPath(scratch.path('walk')))..createSync();
      for (final d in ['a', 'b', 'c']) {
        Directory('${root.path}/$d').createSync();
        File('${root.path}/$d/f').writeAsStringSync('x');
      }
      final closed = '${root.path}/b';
      await Process.run('chmod', ['000', closed]);
      addTearDown(() => Process.run('chmod', ['755', closed]));
      final p = await connectPool();
      addTearDown(p.disconnect);
      final skipped = <String, Smb2ErrorType>{};
      final names = await p
          .streamDirectory(
            scratch.path('walk'),
            recursive: true,
            onError: (path, e) => skipped[path] = e.type,
          )
          .map((e) => e.name)
          .toList();
      expect(names, containsAll(['a/f', 'b', 'c/f']));
      expect(skipped, {'b': Smb2ErrorType.accessDenied});
      await expectLater(
        p.streamDirectory(scratch.path('walk'), recursive: true).drain<void>(),
        throwsType(Smb2ErrorType.accessDenied),
      );
      await expectLater(
        p
            .streamDirectory(
              scratch.path('missing'),
              recursive: true,
              onError: (path, _) => skipped[path] = Smb2ErrorType.unknown,
            )
            .drain<void>(),
        throwsType(Smb2ErrorType.notFound),
      );
    },
    skip: server.kind == ServerKind.windows
        ? 'chmod closes no directory on Windows'
        : null,
  );

  test('streamFile brings its first bytes with the open', () async {
    replace('first', _patterned(9 * _mib));
    final p = await connectPool();
    addTearDown(p.disconnect);
    final sizes = <int>[];
    await for (final chunk in p.streamFile(scratch.path('first'))) {
      expect(_isAt(chunk, sizes.fold(0, (a, b) => a + b)), isTrue);
      sizes.add(chunk.length);
    }
    expect(sizes.take(3), [128 * 1024, 832 * 1024, 4 * _mib]);
    expect(sizes.fold(0, (a, b) => a + b), 9 * _mib);
  });
}
