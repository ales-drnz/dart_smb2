// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Cancellation: calls, connects and transfers that end at once on a line that
/// does not answer, and the handles and buffers they give back.
@Tags(['integration'])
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

void main() {
  final scratch = Scratch('cancel');
  late TcpProxy proxy;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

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
        pipelined: pipelinedRun,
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
    }, tags: 'samba-only');

    test('a cancelled connect still logs its workers off', () async {
      // As the share listing above: the first worker is in its connect when
      // the token comes, and connects once the server answers.
      proxy.holdNewReplies = true;
      final token = Smb2CancelToken();
      final connecting = Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: emptyPasswordUser,
        password: '',
        workers: 2,
        cancelToken: token,
        pipelined: pipelinedRun,
      );
      await eventually(() => proxy.forwarded >= 1);
      token.cancel();
      await expectLater(connecting, throwsType(Smb2ErrorType.cancelled));
      proxy
        ..holdNewReplies = false
        ..releaseReplies();
      // A killed isolate would leave its session open from here on.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(await sessionsOf(emptyPasswordUser), isEmpty);
    }, tags: 'samba-only');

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
          // Past the start that the open brought.
          return file.read(offset: 512 * 1024, length: 1024);
        }, cancelToken: token),
      );
    });
  });

  group('a cancel frees its sync worker', tags: 'any-mode', () {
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
    }, tags: 'samba-only');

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
}
