// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The pool against a server that stops answering: timeouts, the session of a
/// line gone silent, the files a transfer leaves, and a watch.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('hang');
  late TcpProxy proxy;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

  group('a server that hangs', () {
    test('times out an open, a listing and a read, without a crash', () async {
      // libsmb2 once freed the reply of an open twice when it timed out
      // (issue #3).
      Future<void> hang(Future<Object?> Function(Smb2Pool pool) call) async {
        final proxy = await TcpProxy.start();
        final pool = await connectPool(
          workers: 1,
          host: proxy.host,
          timeout: const Duration(seconds: 1),
        );
        try {
          proxy
            ..mode = ProxyMode.blackhole
            ..freeze();
          await expectLater(
            call(pool),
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
        } finally {
          proxy.mode = ProxyMode.forward;
          await pool.disconnect();
          await proxy.close();
        }
      }

      await Future.wait([
        hang((pool) => pool.openFile(seedFile)),
        hang((pool) => pool.listDirectory('')),
        hang((pool) => pool.readFile(seedFile)),
      ]);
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
    }, skip: noTakeover);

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
    }, skip: noWatch);

    test('a program that ends by an error does not wait for it', () async {
      final dir = scratch.path('pw_die');
      final direct = await connectPool(workers: 1);
      await direct.mkdir(dir);
      await direct.disconnect();
      final program = await Process.start(Platform.resolvedExecutable, [
        'run',
        'test/integration/_watch_then_die.dart',
        dir,
      ]);
      final errors = program.stderr.transform(utf8.decoder).join();
      Stopwatch? clock;
      await for (final line
          in program.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (line == 'dies') clock = Stopwatch()..start();
      }
      // The VM waited for the watch, and that for its echo 30 s later.
      expect(await program.exitCode, 255, reason: await errors);
      expect(await errors, contains('Not caught'));
      expect(clock!.elapsed, lessThan(const Duration(seconds: 10)));
    }, skip: noWatch);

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
    }, skip: noWatch);
  });
}
