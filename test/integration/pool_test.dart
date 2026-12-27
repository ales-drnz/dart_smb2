// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:dart_smb2/src/pool/test_hooks.dart' show poolJoined;
// ignore: implementation_imports, the count of live workers is package-internal
import 'package:dart_smb2/src/pool/worker.dart' show Worker;
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('pool');
  late Smb2Pool pool;
  late Directory local;

  setUpAll(() async {
    scratch.create();
    pool = await connectPool(workers: 3);
    local = await Directory.systemTemp.createTemp('dart_smb2_test');
  });
  tearDownAll(() async {
    await pool.disconnect();
    await local.delete(recursive: true);
    scratch.delete();
  });

  group('connect', () {
    test('connects the requested workers', () {
      expect(pool.workerCount, 3);
      expect(pool.isClosed, isFalse);
    });

    test('a wrong password fails with auth through the pool', () async {
      await expectLater(
        Smb2Pool.connect(
          host: server.host,
          share: server.share,
          user: server.user,
          password: 'wrong',
          workers: 2,
          pipelined: pipelinedRun,
        ),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.isAuthError, 'isAuthError', isTrue)
              .having((e) => e.ntStatus, 'ntStatus', 0xC000006D),
        ),
      );
    });

    test('a share that does not exist fails with notFound', () async {
      await expectLater(
        Smb2Pool.connect(
          host: server.host,
          share: 'no_such_share',
          user: server.user,
          password: server.password,
          workers: 1,
          pipelined: pipelinedRun,
        ),
        throwsType(Smb2ErrorType.notFound),
      );
    });

    test('a user with an empty password connects every worker', () async {
      final p = await Smb2Pool.connect(
        host: server.host,
        share: server.share,
        user: emptyPasswordUser,
        password: '',
        workers: 2,
        pipelined: pipelinedRun,
      );
      try {
        expect(await p.exists(seedFile), isTrue);
      } finally {
        await p.disconnect();
      }
    });

    test('without a user every worker reaches a share for guests, which is '
        'read only', () async {
      final p = await Smb2Pool.connect(
        host: server.host,
        share: guestShare,
        workers: 2,
        pipelined: pipelinedRun,
      );
      try {
        expect(p.workerCount, 2);
        expect(await p.readFile(seedFile), hasLength(seedSize));
        final path = scratch.path('as_guest');
        for (final write in [
          () => p.writeFile(path, pattern(10)),
          () => p.mkdir(path),
          () => p.deleteFile(seedFile),
        ]) {
          await expectLater(write(), throwsType(Smb2ErrorType.accessDenied));
        }
        expect(await pool.exists(path), isFalse);
      } finally {
        await p.disconnect();
      }
    }, skip: noGuest);

    test('a user with no password connects as a guest', () async {
      final p = await Smb2Pool.connect(
        host: server.host,
        share: guestShare,
        user: server.user,
        workers: 1,
        pipelined: pipelinedRun,
      );
      try {
        expect(await p.exists(seedFile), isTrue);
      } finally {
        await p.disconnect();
      }
      // This share takes no guests.
      await expectLater(
        Smb2Pool.connect(
          host: server.host,
          share: server.share,
          user: server.user,
          workers: 1,
          pipelined: pipelinedRun,
        ),
        throwsType(Smb2ErrorType.accessDenied),
      );
    }, skip: noGuest);

    // As Samba sees the sessions; the user is not that of the other tests.
    for (final (version, signing, line) in const [
      (Smb2Version.v210, true, r'SMB2_10\s.*HMAC-SHA256'),
      (Smb2Version.v302, true, r'SMB3_02\s.*AES-128-CMAC'),
      (Smb2Version.v311, true, r'SMB3_11\s.*[^(]AES-128-GMAC'),
      (Smb2Version.v302, false, r'SMB3_02\s+-\s+-'),
    ]) {
      test('${version.name} is the dialect of every worker (signing: '
          '$signing)', () async {
        final p = await Smb2Pool.connect(
          host: server.host,
          share: server.share,
          user: emptyPasswordUser,
          password: '',
          workers: 2,
          version: version,
          signing: signing,
          pipelined: pipelinedRun,
        );
        try {
          // The pool is given once its first worker is connected.
          await poolJoined(p);
          final sessions = await sessionsOf(emptyPasswordUser);
          expect(sessions, hasLength(2));
          expect(sessions, everyElement(contains(RegExp(line))));
        } finally {
          await p.disconnect();
        }
        await eventually(
          () async => (await sessionsOf(emptyPasswordUser)).isEmpty,
        );
      }, tags: 'samba-only');
    }

    test('the domain reaches the server', () async {
      final proxy = await TcpProxy.start();
      addTearDown(proxy.close);
      final sent = BytesBuilder();
      proxy.onRequest = sent.add;
      final p = await Smb2Pool.connect(
        host: proxy.host,
        share: server.share,
        user: server.user,
        password: server.password,
        domain: 'STUDIODOM',
        workers: 1,
        pipelined: pipelinedRun,
      );
      await p.disconnect();
      // UTF-16 in the clear, in the message that authenticates.
      expect(
        String.fromCharCodes(sent.takeBytes()),
        contains('STUDIODOM'.split('').map((c) => '$c\x00').join()),
      );
    });

    test('listSharesOn lists the share', () async {
      final shares = await Smb2Pool.listSharesOn(
        host: server.host,
        user: server.user,
        password: server.password,
      );
      expect(shares.map((s) => s.name), contains(server.share));
    });

    test('listSharesOn does not wait for the logoff', () async {
      final proxy = await TcpProxy.start();
      addTearDown(proxy.close);
      proxy.onRequest = (data) {
        // TREE_DISCONNECT, the first request after the listing.
        if (data.length > 17 && data[16] == 4 && data[17] == 0) {
          proxy.freeze();
        }
      };
      final clock = Stopwatch()..start();
      final shares = await Smb2Pool.listSharesOn(
        host: proxy.host,
        user: server.user,
        password: server.password,
        timeout: const Duration(seconds: 6),
      );
      expect(shares.map((s) => s.name), contains(server.share));
      expect(clock.elapsed, lessThan(const Duration(seconds: 4)));
      proxy
        ..onRequest = null
        ..thaw();
    });

    test('listSharesOn reports the failure of its isolate', () async {
      await expectLater(
        Smb2Pool.listSharesOn(
          host: server.host,
          user: server.user,
          password: 'wrong',
        ),
        throwsA(isA<Smb2Exception>()),
      );
    });

    test('listSharesOn signs when asked', () async {
      final shares = await Smb2Pool.listSharesOn(
        host: server.host,
        user: server.user,
        password: server.password,
        signing: true,
      );
      expect(shares.map((s) => s.name), contains(server.share));
      await expectLater(
        Smb2Pool.listSharesOn(host: server.host, signing: true),
        throwsType(Smb2ErrorType.accessDenied),
      );
    });

    test('a closed pool refuses calls with state', () async {
      final p = await connectPool(workers: 1);
      await p.disconnect();
      await p.disconnect();
      expect(p.isClosed, isTrue);
      await expectLater(p.stat(seedFile), throwsType(Smb2ErrorType.state));
    });

    test('a second disconnect waits for the first', () async {
      final p = await connectPool(workers: 3);
      final alive = Worker.debugAlive;
      final first = p.disconnect();
      final second = p.disconnect();
      expect(second, same(first));
      await second;
      // Not back before the workers are closed.
      expect(Worker.debugAlive, alive - 3);
    });

    test('a pool without a timeout connects and answers', () async {
      final p = await connectPool(workers: 1, timeout: Duration.zero);
      try {
        expect((await p.stat(seedFile)).size, seedSize);
      } finally {
        await p.disconnect();
      }
    });

    test('a sealed session negotiates AES-GCM on SMB 3.1.1', () async {
      final p = await Smb2Pool.connect(
        host: server.host,
        share: server.share,
        user: server.user,
        password: server.password,
        workers: 1,
        seal: true,
        pipelined: pipelinedRun,
      );
      try {
        await p.writeFile(scratch.path('sealed'), pattern(4096));
        expect(await p.readFile(scratch.path('sealed')), pattern(4096));
        expect(
          await inContainer(['smbstatus', '-b']),
          matches(RegExp(r'SMB3_11\s+\S*\(AES-(128|256)-GCM\)')),
        );
      } finally {
        await p.disconnect();
      }
    }, tags: 'samba-only');
  });

  group('reads and metadata', () {
    test('readFile, readFileRange, stat, fileSize and exists', () async {
      expect((await pool.readFile(seedFile)).length, seedSize);
      expect(
        (await pool.readFileRange(seedFile, offset: 10, length: 20)).length,
        20,
      );
      expect((await pool.stat(seedFile)).size, seedSize);
      expect(await pool.fileSize(seedFile), seedSize);
      expect(await pool.exists(seedFile), isTrue);
      expect(await pool.exists('no_such_file'), isFalse);
      await expectLater(
        pool.stat('no/such'),
        throwsType(Smb2ErrorType.notFound),
      );
    });

    test('listDirectory, statvfs, echo and readlink', () async {
      final root = await pool.listDirectory('');
      expect(root.map((e) => e.name), contains(seedFile));
      expect((await pool.statvfs('')).totalSize, greaterThan(0));
      await pool.echo();
      await expectLater(pool.readlink(seedFile), throwsA(isA<Smb2Exception>()));
    });

    test('200 parallel stats spread over the workers', () async {
      final stats = await Future.wait([
        for (var i = 0; i < 200; i++) pool.stat(seedFile),
      ]);
      expect(stats.every((s) => s.size == seedSize), isTrue);
    });

    test('a large file reads back whole through readFile', () async {
      final data = pattern(20 * 1024 * 1024 + 3);
      final path = scratch.path('large.bin');
      await pool.writeFile(path, data);
      expect(sameBytes(await pool.readFile(path), data), isTrue);
    });
  });

  group('handles', () {
    test('openFileWithSize, readFromHandle and closeHandle', () async {
      final (h, size) = await pool.openFileWithSize(seedFile);
      expect(size, seedSize);
      expect((await pool.readFromHandle(h, offset: 5, length: 10)).length, 10);
      await pool.closeHandle(h);
      await pool.closeHandle(h);
      expect(h.isClosed, isTrue);
      await expectLater(
        pool.readFromHandle(h, length: 1),
        throwsType(Smb2ErrorType.state),
      );
    });

    test('a handle knows the size of its file and reads, writes and closes '
        'itself', () async {
      final h = await pool.openFile(seedFile);
      expect(h.size, seedSize);
      final bytes = await h.read(offset: 5, length: 10);
      expect(
        sameBytes(
          bytes,
          await pool.readFileRange(seedFile, offset: 5, length: 10),
        ),
        isTrue,
      );
      await h.close();
      expect(h.isClosed, isTrue);
      await expectLater(h.read(length: 1), throwsType(Smb2ErrorType.state));

      final path = scratch.path('wh_methods.bin');
      final w = await pool.openFileWrite(path, truncate: true);
      expect(w.size, isNull);
      await w.write(Uint8List.fromList([7, 8, 9]));
      await w.write(Uint8List.fromList([1]), offset: 1);
      await w.close();
      expect(await pool.readFile(path), [7, 1, 9]);
    });

    test('write handle: write, fsync, ftruncate', () async {
      final path = scratch.path('wh.bin');
      final h = await pool.openFileWrite(path, truncate: true);
      expect(h.writable, isTrue);
      await pool.writeToHandle(h, Uint8List.fromList([1, 2, 3, 4]));
      await pool.fsyncHandle(h);
      await pool.ftruncateHandle(h, 3);
      await pool.closeHandle(h);
      expect(await pool.readFile(path), [1, 2, 3]);
    });

    test('withFile closes on success and on error', () async {
      final size = await pool.withFile(seedFile, (f) async {
        expect((await f.read(length: 8)).length, 8);
        expect(f.path, seedFile);
        return f.size;
      });
      expect(size, seedSize);
      await expectLater(
        pool.withFile(seedFile, (_) => throw StateError('boom')),
        throwsStateError,
      );
      final known = await pool.withFile(seedFile, (f) => f.size, knownSize: 7);
      expect(known, 7);
    });
  });

  group('streaming', () {
    late Uint8List data;
    late String path;

    setUpAll(() async {
      data = pattern(9 * 1024 * 1024 + 17);
      path = scratch.path('stream.bin');
      await pool.writeFile(path, data);
    });

    for (final chunk in [64 * 1024, 1024 * 1024, 16 * 1024 * 1024]) {
      test(
        'streamFile with $chunk-byte chunks yields every byte in order',
        () async {
          final progress = <int>[];
          final chunks = await pool
              .streamFile(
                path,
                chunkSize: chunk,
                onProgress: (r, t) {
                  expect(t, data.length);
                  progress.add(r);
                },
              )
              .toList();
          expect(chunks.every((c) => c.length <= chunk), isTrue);
          expect(sameBytes([for (final c in chunks) ...c], data), isTrue);
          expect(progress.last, data.length);
        },
      );
    }

    for (final (start, end) in [
      (0, 1),
      (1000, 5000),
      (5 * 1024 * 1024 - 3, 9 * 1024 * 1024 + 17),
      (9 * 1024 * 1024 + 10, null),
      (123, 123),
      (9 * 1024 * 1024 + 17, null),
      (10 * 1024 * 1024, 11 * 1024 * 1024),
      (4 * 1024 * 1024, 40 * 1024 * 1024),
    ]) {
      test('streamFile from $start to $end yields that range', () async {
        final last = min(end ?? data.length, data.length);
        final want = start >= last ? Uint8List(0) : data.sublist(start, last);
        var total = -1;
        final chunks = await pool
            .streamFile(
              path,
              chunkSize: 1024 * 1024,
              start: start,
              end: end,
              onProgress: (r, t) => total = t,
            )
            .toList();
        expect(sameBytes([for (final c in chunks) ...c], want), isTrue);
        expect(chunks.every((c) => c.length <= 1024 * 1024), isTrue);
        if (want.isNotEmpty) expect(total, want.length);
      });
    }

    test('past 4 GiB a file is written, read and streamed', () async {
      const at = (4 << 30) - 100;
      final path = scratch.path('past_4gib');
      final data = pattern(300, 5);
      // Sparse: only these bytes take room.
      await pool.writeFileRange(path, data, offset: at);
      expect(await pool.fileSize(path), at + data.length);
      expect(await pool.readFileRange(path, offset: at, length: 300), data);
      expect(
        await pool.streamFile(path, start: at + 90).expand((c) => c).toList(),
        data.sublist(90),
      );
      final (h, size) = await pool.openFileWithSize(path);
      expect(size, at + data.length);
      expect(
        await pool.readFromHandle(h, offset: at + 100, length: 500),
        data.sublist(100),
      );
      await pool.closeHandle(h);
      await pool.deleteFile(path);
    });

    test('a directory of thousands of entries lists whole', () async {
      const count = 5000;
      final dir = scratch.path('many');
      Directory(hostPath(dir)).createSync();
      for (var i = 0; i < count; i++) {
        File(hostPath('$dir/entry number $i')).createSync();
      }
      final names = {for (var i = 0; i < count; i++) 'entry number $i'};
      expect({for (final e in await pool.listDirectory(dir)) e.name}, names);
      expect(await pool.listDirectory(dir), hasLength(count));
    });

    test('streamFile refuses a range that is not one', () async {
      await expectLater(
        pool.streamFile(path, start: -1).toList(),
        throwsType(Smb2ErrorType.invalidParam),
      );
      await expectLater(
        pool.streamFile(path, start: 10, end: 9).toList(),
        throwsType(Smb2ErrorType.invalidParam),
      );
    });

    test('streamFile of an empty file yields nothing', () async {
      final empty = scratch.path('empty.bin');
      await pool.writeFile(empty, Uint8List(0));
      expect(await pool.streamFile(empty).toList(), isEmpty);
    });

    test('the first chunks are 128 KiB, then the rest of 960 KiB', () async {
      Future<List<int>> sizes(int chunkSize, {int start = 0, int? end}) async =>
          [
            await for (final c in pool.streamFile(
              path,
              chunkSize: chunkSize,
              start: start,
              end: end,
            ))
              c.length,
          ];
      const kib = 1024;
      expect((await sizes(1024 * kib)).take(3), [
        128 * kib,
        832 * kib,
        1024 * kib,
      ]);
      expect((await sizes(1024 * kib, start: 77)).take(3), [
        128 * kib,
        832 * kib,
        1024 * kib,
      ]);
      // A chunk is never larger than chunkSize, nor past the end.
      expect(await sizes(100 * kib, end: 250 * kib), [
        100 * kib,
        100 * kib,
        50 * kib,
      ]);
      expect(await sizes(1024 * kib, end: 128 * kib), [128 * kib]);
      expect(await sizes(1024 * kib, end: 129 * kib), [128 * kib, kib]);
    });

    test('cancelling the subscription closes the handle', () async {
      final first = await pool.streamFile(path, chunkSize: 1024 * 1024).first;
      // What the open brings.
      expect(first.length, 128 * 1024);
      // The read-ahead chunk is dropped; the pool stays usable.
      expect((await pool.stat(path)).size, data.length);
    });

    test('downloadToFile writes the file atomically', () async {
      final dest = '${local.path}/download.bin';
      var last = 0;
      final n = await pool.downloadToFile(
        path,
        dest,
        onProgress: (r, t) => last = r,
      );
      expect(n, data.length);
      expect(last, data.length);
      expect(sameBytes(await File(dest).readAsBytes(), data), isTrue);
      expect(
        local.listSync().map((e) => e.path).where((p) => p.contains('.part-')),
        isEmpty,
      );
    });

    test('a failed download leaves the destination as it was', () async {
      final dest = '${local.path}/kept.txt';
      await File(dest).writeAsString('old');
      await expectLater(
        pool.downloadToFile('no_such_file', dest),
        throwsType(Smb2ErrorType.notFound),
      );
      expect(await File(dest).readAsString(), 'old');
      expect(local.listSync().where((e) => e.path.contains('.part-')), isEmpty);
    });

    test(
      'a cancelled download throws cancelled and removes its part file',
      () async {
        final dest = '${local.path}/cancelled.bin';
        final token = Smb2CancelToken();
        final future = pool.downloadToFile(
          path,
          dest,
          chunkSize: 256 * 1024,
          cancelToken: token,
          onProgress: (r, _) {
            if (r >= 1024 * 1024) token.cancel('stop');
          },
        );
        await expectLater(
          future,
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.isCancelled,
              'isCancelled',
              isTrue,
            ),
          ),
        );
        expect(File(dest).existsSync(), isFalse);
        expect(
          local.listSync().where((e) => e.path.contains('.part-')),
          isEmpty,
        );
        expect(token.listenerCount, 0);
      },
    );

    test('streamWrite writes a stream through one handle', () async {
      final out = scratch.path('streamed.bin');
      await pool.streamWrite(
        out,
        Stream.fromIterable([
          for (var o = 0; o < data.length; o += 1024 * 1024)
            Uint8List.sublistView(
              data,
              o,
              o + 1024 * 1024 > data.length ? data.length : o + 1024 * 1024,
            ),
        ]),
      );
      expect(sameBytes(await pool.readFile(out), data), isTrue);
    });
  });

  group('cancellation', () {
    test('a cancelled token fails calls at once', () async {
      final token = Smb2CancelToken()..cancel();
      await expectLater(
        pool.listDirectory('', cancelToken: token),
        throwsType(Smb2ErrorType.cancelled),
      );
      await expectLater(
        pool.openFile(seedFile, cancelToken: token),
        throwsType(Smb2ErrorType.cancelled),
      );
    });
  });

  group('writes and management', () {
    test('writeFile, writeFileRange, truncate, setFileTimes', () async {
      final path = scratch.path('w.bin');
      await pool.writeFile(path, Uint8List.fromList([1, 2, 3]));
      await pool.writeFileRange(path, Uint8List.fromList([9]), offset: 4);
      expect(await pool.readFile(path), [1, 2, 3, 0, 9]);
      await pool.truncate(path, 2);
      expect(await pool.fileSize(path), 2);
      final when = DateTime.utc(2021, 3, 4, 5, 6, 7);
      await pool.setFileTimes(path, modified: when);
      expect((await pool.stat(path)).modified, when);
    });

    test('mkdir, rename, deleteFile, rmdir with typed failures', () async {
      final dir = scratch.path('m');
      await pool.mkdir(dir);
      await expectLater(
        pool.mkdir(dir),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      await pool.writeFile('$dir/a', Uint8List(1));
      await expectLater(pool.rmdir(dir), throwsType(Smb2ErrorType.notEmpty));
      await pool.rename('$dir/a', '$dir/b');
      await pool.deleteFile('$dir/b');
      await pool.rmdir(dir);
      expect(await pool.exists(dir), isFalse);
    });

    test('parallel writes from every worker', () async {
      await Future.wait([
        for (var i = 0; i < 12; i++)
          pool.writeFile(scratch.path('p$i.bin'), Uint8List.fromList([i])),
      ]);
      for (var i = 0; i < 12; i++) {
        expect(await pool.readFile(scratch.path('p$i.bin')), [i]);
      }
    });

    test('the pool replaces an existing file only when asked', () async {
      final a = scratch.path('prn_a'), b = scratch.path('prn_b');
      await pool.writeFile(a, pattern(5));
      await pool.writeFile(b, pattern(7));
      await expectLater(
        pool.rename(a, b),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      await pool.rename(a, b, overwrite: true);
      expect(await pool.readFile(b), pattern(5));
    });

    test('a directory is never replaced', () async {
      final f = scratch.path('rn_file'), d = scratch.path('rn_dir');
      await pool.writeFile(f, pattern(3));
      await pool.mkdir(d);
      await expectLater(
        pool.rename(f, d, overwrite: true),
        throwsA(isA<Smb2Exception>()),
      );
      expect((await pool.stat(d)).isDirectory, isTrue);
    });

    test('overwrite to a free name is a plain rename', () async {
      final a = scratch.path('rn_free_a'), b = scratch.path('rn_free_b');
      await pool.writeFile(a, pattern(4));
      await pool.rename(a, b, overwrite: true);
      expect(await pool.readFile(b), pattern(4));
    });
  });

  group('links', () {
    test('a hard link shares the data', () async {
      final f = scratch.path('hl_src'), l = scratch.path('hl_link');
      await pool.writeFile(f, pattern(100));
      await pool.link(f, l);
      await pool.writeFileRange(f, Uint8List.fromList([9, 9]));
      expect((await pool.readFile(l)).sublist(0, 2), [9, 9]);
      await expectLater(
        pool.link(f, l),
        throwsType(Smb2ErrorType.alreadyExists),
      );
    });

    test('a symbolic link reads back its target', () async {
      final l = scratch.path('sl_link');
      await pool.writeFile(scratch.path('sl_target'), pattern(8));
      await pool.symlink('sl_target', l);
      expect(await pool.readlink(l), 'sl_target');
      final entry = (await pool.listDirectory(
        scratch.dir,
      )).firstWhere((e) => e.name == 'sl_link');
      expect(entry.stat.type, Smb2FileType.link);
      final client = connectClient();
      try {
        client.symlink('sl_target', scratch.path('sl_client'));
        expect(client.readlink(scratch.path('sl_client')), 'sl_target');
      } finally {
        client.disconnect();
      }
    }, skip: noSymlink);

    test('a symbolic link over an existing name fails', () async {
      final l = scratch.path('sl_taken');
      await pool.writeFile(l, pattern(1));
      await expectLater(
        pool.symlink('anything', l),
        throwsType(Smb2ErrorType.alreadyExists),
      );
    });
  });

  group('watch', () {
    test('streams the pool\'s own changes', () async {
      final dir = scratch.path('pw');
      await pool.mkdir(dir);
      final events = StreamIterator(pool.watch(dir));
      // The first event proves the watch is up; keep writing until then.
      final writer = Timer.periodic(
        const Duration(milliseconds: 300),
        (_) => pool.writeFile('$dir/ping', pattern(1)).ignore(),
      );
      try {
        await collect(events, (got) => got.isNotEmpty);
      } finally {
        writer.cancel();
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await pool.writeFile('$dir/file', pattern(2));
      await pool.deleteFile('$dir/file');
      final got = await collect(
        events,
        (got) => got.contains(
          Smb2ChangeEvent(Smb2ChangeAction.removed, '$dir/file'),
        ),
      );
      expect(
        got,
        containsAllInOrder([
          Smb2ChangeEvent(Smb2ChangeAction.added, '$dir/file'),
          Smb2ChangeEvent(Smb2ChangeAction.removed, '$dir/file'),
        ]),
      );
      await events.cancel();
      // The watch's handle is closed: the directory can go.
      await pool.rmdir(dir, recursive: true);
    }, skip: noWatch);

    test('a recursive watch reports what changes below', () async {
      final dir = scratch.path('pw_deep');
      await pool.mkdir(dir);
      await pool.mkdir('$dir/a');
      await pool.mkdir('$dir/a/b');
      final deep = StreamIterator(pool.watch(dir, recursive: true));
      final flat = <Smb2ChangeEvent>[];
      final flatWatch = pool.watch(dir).listen(flat.add);
      final writer = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => pool.writeFile('$dir/ping', pattern(1)).ignore(),
      );
      try {
        await collect(deep, (got) => got.isNotEmpty);
        await eventually(() => flat.isNotEmpty);
      } finally {
        writer.cancel();
      }
      final below = Smb2ChangeEvent(Smb2ChangeAction.added, '$dir/a/b/file');
      await pool.writeFile('$dir/a/b/file', pattern(2));
      expect(
        await collect(deep, (got) => got.contains(below)),
        contains(below),
      );
      // The other watch hears of a file beside it, not of that one.
      await pool.writeFile('$dir/last', pattern(1));
      await eventually(() => flat.any((e) => e.path == '$dir/last'));
      expect(flat, isNot(contains(below)));
      await deep.cancel();
      await flatWatch.cancel();
      await pool.rmdir(dir, recursive: true);
    }, skip: noWatch);

    test('an idle watch stops at once, without waiting for a poll', () async {
      final dir = scratch.path('pw_idle');
      await pool.mkdir(dir);
      final events = StreamIterator(pool.watch(dir));
      final writer = Timer.periodic(
        const Duration(milliseconds: 300),
        (_) => pool.writeFile('$dir/ping', pattern(1)).ignore(),
      );
      try {
        await collect(events, (got) => got.isNotEmpty);
      } finally {
        writer.cancel();
      }
      // Nothing changes now: the isolate waits on its socket and its
      // wake-up channel, and the stop ends that wait.
      await Future<void>.delayed(const Duration(seconds: 1));
      final clock = Stopwatch()..start();
      await events.cancel();
      // A close and a logoff, not the rest of a wait.
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      await pool.rmdir(dir, recursive: true);
    }, skip: noWatch);

    test('a missing directory ends the stream with notFound', () async {
      await expectLater(
        pool.watch(scratch.path('pw_missing')).toList(),
        throwsType(Smb2ErrorType.notFound),
      );
    });

    test('the token ends the stream with cancelled', () async {
      final token = Smb2CancelToken();
      final done = pool.watch(scratch.dir, cancelToken: token).toList();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      token.cancel();
      await expectLater(done, throwsType(Smb2ErrorType.cancelled));
    }, skip: noWatch);

    test('disconnect ends the stream', () async {
      final p = await connectPool(workers: 1);
      final done = p.watch(scratch.dir).toList();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await p.disconnect();
      expect(await done, isEmpty);
    }, skip: noWatch);

    test('cancelling at once leaves no session behind', () async {
      // Its own user, so the sessions of the other tests do not count.
      final p = await Smb2Pool.connect(
        host: server.host,
        share: server.share,
        user: emptyPasswordUser,
        password: '',
        workers: 1,
        pipelined: pipelinedRun,
      );
      final sub = p.watch(scratch.dir).listen((_) {});
      await sub.cancel();
      await p.disconnect();
      expect(await sessionsOf(emptyPasswordUser), isEmpty);
      // Still none once a leaked isolate would have connected.
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(await sessionsOf(emptyPasswordUser), isEmpty);
    }, tags: 'samba-only');
  });

  group('trees', () {
    test('a walk on 4 workers yields what a walk on 1 does', () async {
      final root = scratch.path('wide');
      for (var a = 0; a < 5; a++) {
        for (var b = 0; b < 3; b++) {
          await pool.mkdir('$root/d$a/e$b', recursive: true);
          await pool.writeFile('$root/d$a/e$b/f', pattern(a + b + 1));
        }
        await pool.writeFile('$root/d$a/g', pattern(a + 1));
      }
      Future<List<String>> walk(int workers) async {
        final p = await connectPool(workers: workers);
        try {
          return await p
              .streamDirectory(root, recursive: true)
              .map((e) => e.name)
              .toList();
        } finally {
          await p.disconnect();
        }
      }

      final one = await walk(1);
      expect(one, hasLength(5 * (1 + 1 + 3 * 2)));
      expect(await walk(4), one);
    });

    test('copyTree on 4 workers reports the sum of its copies', () async {
      final root = scratch.path('wide_copy');
      await pool.mkdir('$root/d0', recursive: true);
      await pool.mkdir('$root/d1');
      for (var i = 0; i < 6; i++) {
        await pool.writeFile('$root/d${i % 2}/f$i', pattern(1000 * (i + 1)));
      }
      final p = await connectPool(workers: 4);
      try {
        final seen = <int>[];
        var last = 0;
        final total = await p.copyTree(
          root,
          scratch.path('wide_copied'),
          onProgress: (copied, all) {
            expect(copied, greaterThanOrEqualTo(last));
            expect(all, 21000);
            last = copied;
            seen.add(copied);
          },
        );
        expect(total, 21000);
        expect(seen.last, 21000);
        for (var i = 0; i < 6; i++) {
          expect(
            await p.readFile(scratch.path('wide_copied/d${i % 2}/f$i')),
            pattern(1000 * (i + 1)),
          );
        }
      } finally {
        await p.disconnect();
      }
    });

    test(
      'mkdir -p creates the missing levels and accepts existing ones',
      () async {
        final deep = scratch.path('mk/a/b/c');
        await pool.mkdir(deep, recursive: true);
        expect((await pool.stat(deep)).isDirectory, isTrue);
        await pool.mkdir(deep, recursive: true);
        await pool.mkdir(scratch.path('mk/a'), recursive: true);
        await pool.writeFile(scratch.path('mk/file'), pattern(1));
        await expectLater(
          pool.mkdir(scratch.path('mk/file/below'), recursive: true),
          // ksmbd answers STATUS_UNEXPECTED_IO_ERROR.
          throwsType(
            server.kind == ServerKind.ksmbd
                ? Smb2ErrorType.io
                : Smb2ErrorType.notADirectory,
          ),
        );
      },
    );

    test('rmdir -r removes a tree with files, links and directories', () async {
      final root = scratch.path('rm');
      await pool.mkdir('$root/x/y', recursive: true);
      for (var i = 0; i < 7; i++) {
        await pool.writeFile('$root/x/f$i', pattern(i + 1));
      }
      await pool.writeFile('$root/x/y/z', pattern(3));
      if (noSymlink == null) await pool.symlink('f0', '$root/x/link');
      await pool.rmdir(root, recursive: true);
      expect(await pool.exists(root), isFalse);
      await expectLater(
        pool.rmdir(scratch.path('rm_missing'), recursive: true),
        throwsType(Smb2ErrorType.notFound),
      );
    });

    test('rmdir -r refuses the share root', () async {
      for (final root in ['', '/', r'\', '//']) {
        expect(() => pool.rmdir(root, recursive: true), throwsArgumentError);
      }
      expect(await pool.exists(seedFile), isTrue);
    });

    test('rmdir -r removes a link made over SMB, not its target', () async {
      final target = scratch.path('rml_target');
      await pool.mkdir(target);
      await pool.writeFile('$target/keep', pattern(1));
      final link = scratch.path('rml_link');
      // Samba refuses a directory link over SMB; a file link to a
      // directory is a reparse point all the same.
      await pool.symlink('rml_target', link);
      await pool.rmdir(link, recursive: true);
      expect(await pool.exists(link), isFalse);
      expect(await pool.readFile('$target/keep'), pattern(1));
    }, skip: noSymlink);

    test('rmdir -r does not go through a link Samba follows', () async {
      final out = scratch.path('rmf_out');
      await pool.mkdir(out);
      await pool.writeFile('$out/keep', pattern(1));
      final tree = scratch.path('rmf_tree');
      await pool.mkdir(tree);
      await pool.writeFile('$tree/file', pattern(1));
      Link(hostPath('$tree/out')).createSync('../rmf_out');
      Link(hostPath(scratch.path('rmf_link'))).createSync('rmf_out');
      // Samba shows both links as directories and cannot remove them;
      // nothing is removed.
      for (final path in [tree, scratch.path('rmf_link'), out]) {
        await expectLater(
          pool.rmdir(path, recursive: true),
          throwsType(Smb2ErrorType.notSupported),
        );
      }
      expect(await pool.readFile('$out/keep'), pattern(1));
      expect(await pool.readFile('$tree/file'), pattern(1));
      Link(hostPath('$tree/out')).deleteSync();
      Link(hostPath(scratch.path('rmf_link'))).deleteSync();
      await pool.rmdir(tree, recursive: true);
      expect(await pool.exists(tree), isFalse);
    }, tags: 'samba-only');

    test('rmdir -r leaves the target of a link the server does not '
        'follow', () async {
      final out = scratch.path('rmn_out');
      await pool.mkdir(out);
      await pool.writeFile('$out/keep', pattern(1));
      final tree = scratch.path('rmn_tree');
      await pool.mkdir(tree);
      await pool.writeFile('$tree/file', pattern(1));
      final link = Link(hostPath('$tree/out'))
        ..createSync(Directory(hostPath(out)).absolute.path);
      if (server.kind == ServerKind.ksmbd) {
        // It lists the link and opens nothing through it: the tree stays.
        await expectLater(
          pool.rmdir(tree, recursive: true),
          throwsA(isA<Smb2Exception>()),
        );
        link.deleteSync();
      }
      await pool.rmdir(tree, recursive: true);
      expect(await pool.exists(tree), isFalse);
      expect(await pool.readFile('$out/keep'), pattern(1));
    }, skip: server.kind == ServerKind.samba ? 'Samba follows it' : null);

    test('rmdir -r stops at the first failure', () async {
      final root = scratch.path('rm_stop');
      await pool.mkdir('$root/sub', recursive: true);
      for (var i = 0; i < 30; i++) {
        await pool.writeFile('$root/f$i', pattern(1));
      }
      await pool.writeFile('$root/sub/locked', pattern(1));
      // Another client holds it open, which Samba takes as in use.
      final holder = connectClient();
      final handle = holder.openFile('$root/sub/locked');
      try {
        await expectLater(
          pool.rmdir(root, recursive: true),
          throwsA(isA<Smb2Exception>()),
        );
        final left = await pool.streamDirectory(root, recursive: true).length;
        await Future<void>.delayed(const Duration(seconds: 1));
        // Nothing went on after the failure.
        expect(await pool.streamDirectory(root, recursive: true).length, left);
        expect(await pool.exists('$root/sub'), isTrue);
      } finally {
        holder
          ..closeHandle(handle)
          ..disconnect();
      }
      await pool.rmdir(root, recursive: true);
    });

    test('streamDirectory and copyTree do not loop through links', () async {
      final root = scratch.path('loop');
      await pool.mkdir('$root/a', recursive: true);
      await pool.writeFile('$root/a/f', pattern(10));
      Link(hostPath('$root/a/up')).createSync('..');
      Link(hostPath('$root/a/out')).createSync('../../rml_none');
      Directory(hostPath(scratch.path('rml_none'))).createSync();
      File(hostPath(scratch.path('rml_none/x'))).writeAsBytesSync([1]);
      try {
        final names = await pool
            .streamDirectory(root, recursive: true)
            .map((e) => e.name)
            .toList();
        expect(names, unorderedEquals(['a', 'a/f', 'a/up', 'a/out']));
        final copied = scratch.path('loop_copy');
        expect(await pool.copyTree(root, copied), 10);
        expect(
          await pool
              .streamDirectory(copied, recursive: true)
              .map((e) => e.name)
              .toList(),
          unorderedEquals(['a', 'a/f']),
        );
      } finally {
        Link(hostPath('$root/a/up')).deleteSync();
        Link(hostPath('$root/a/out')).deleteSync();
      }
    });

    test('streamDirectory lists a tree depth first, relative names', () async {
      final root = scratch.path('ls');
      await pool.mkdir('$root/a/b', recursive: true);
      await pool.writeFile('$root/a/b/f', pattern(1));
      await pool.writeFile('$root/a/g', pattern(1));
      await pool.writeFile('$root/top', pattern(1));
      final flat = await pool.streamDirectory(root).map((e) => e.name).toList();
      expect(flat, unorderedEquals(['a', 'top']));
      final tree = await pool
          .streamDirectory(root, recursive: true)
          .map((e) => e.name)
          .toList();
      expect(tree, unorderedEquals(['a', 'a/b', 'a/b/f', 'a/g', 'top']));
      expect(tree.indexOf('a'), lessThan(tree.indexOf('a/b')));
      expect(tree.indexOf('a/b'), lessThan(tree.indexOf('a/b/f')));
      final first = await pool.streamDirectory(root, recursive: true).first;
      expect(first.name, isNotEmpty);
    });
  });

  group('copies', () {
    test('copy copies a file on the server and reports its progress', () async {
      final src = scratch.path('cp_src'), dst = scratch.path('cp_dst');
      final data = pattern(3 * 1024 * 1024 + 17, 5);
      await pool.writeFile(src, data);
      final progress = <(int, int)>[];
      final copies = Smb2Pool.debugServerCopies;
      final n = await pool.copy(
        src,
        dst,
        chunkSize: 1024 * 1024,
        onProgress: (c, t) => progress.add((c, t)),
      );
      expect(n, data.length);
      expect(await pool.readFile(dst), data);
      // One request of the server's for the whole file: no chunks here.
      expect(Smb2Pool.debugServerCopies - copies, 1);
      expect(progress, [(data.length, data.length)]);
      await expectLater(
        pool.copy(src, dst),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      await pool.writeFile(src, pattern(10, 9));
      await pool.copy(src, dst, overwrite: true);
      expect(await pool.readFile(dst), pattern(10, 9));
      final names = await pool.streamDirectory(scratch.dir).toList();
      expect(names.where((e) => e.name.contains('.part-')), isEmpty);
    });

    test('a cancelled copy leaves no temporary file', () async {
      final src = scratch.path('cpc_src'), dst = scratch.path('cpc_dst');
      await pool.writeFile(src, pattern(2 * 1024 * 1024));
      final token = Smb2CancelToken();
      await expectLater(
        pool.copy(
          src,
          dst,
          chunkSize: 256 * 1024,
          cancelToken: token,
          onProgress: (c, _) => token.cancel(),
        ),
        throwsType(Smb2ErrorType.cancelled),
      );
      expect(await pool.exists(dst), isFalse);
      final names = await pool.streamDirectory(scratch.dir).toList();
      expect(names.where((e) => e.name.startsWith('cpc_dst.part-')), isEmpty);
    });

    test('copyTree copies a tree with total progress', () async {
      final src = scratch.path('ct_src'), dst = scratch.path('ct_dst');
      await pool.mkdir('$src/d/e', recursive: true);
      await pool.writeFile('$src/a', pattern(1000));
      await pool.writeFile('$src/d/b', pattern(2000, 1));
      await pool.writeFile('$src/d/e/c', pattern(3000, 2));
      await pool.mkdir('$src/empty');
      var last = (0, 0);
      final n = await pool.copyTree(
        src,
        dst,
        onProgress: (c, t) => last = (c, t),
      );
      expect(n, 6000);
      expect(last, (6000, 6000));
      expect(await pool.readFile('$dst/d/e/c'), pattern(3000, 2));
      expect((await pool.stat('$dst/empty')).isDirectory, isTrue);
      await expectLater(
        pool.copyTree(src, dst),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      expect(await pool.copyTree(src, dst, overwrite: true), 6000);
    });
  });

  group('uploads', () {
    test('streamWrite reports the bytes the server took', () async {
      final progress = <(int, int)>[];
      final chunks = [pattern(1000), pattern(500), pattern(250)];
      final n = await pool.streamWrite(
        scratch.path('sw'),
        Stream.fromIterable(chunks),
        length: 1750,
        onProgress: (s, t) => progress.add((s, t)),
      );
      expect(n, 1750);
      expect(progress, [(1000, 1750), (1500, 1750), (1750, 1750)]);
      final unknown = <int>[];
      await pool.streamWrite(
        scratch.path('sw2'),
        Stream.fromIterable(chunks),
        onProgress: (_, t) => unknown.add(t),
      );
      expect(unknown, everyElement(-1));
    });

    test('uploadFile writes atomically with progress', () async {
      final file = File('${local.path}/up.bin');
      final data = pattern(5 * 1024 * 1024 + 3, 7);
      await file.writeAsBytes(data);
      final dst = scratch.path('up');
      await pool.writeFile(dst, pattern(4));
      final progress = <(int, int)>[];
      final n = await pool.uploadFile(
        file.path,
        dst,
        chunkSize: 2 * 1024 * 1024,
        onProgress: (s, t) => progress.add((s, t)),
      );
      expect(n, data.length);
      expect(progress.map((p) => p.$1), [
        2 * 1024 * 1024,
        4 * 1024 * 1024,
        data.length,
      ]);
      expect(progress.every((p) => p.$2 == data.length), isTrue);
      expect(await pool.readFile(dst), data);
      await expectLater(
        pool.uploadFile('${local.path}/missing', dst),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.type, 'type', Smb2ErrorType.notFound)
              .having((e) => e.path, 'path', '${local.path}/missing'),
        ),
      );
    });
  });
}
