// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The pool on a link that is slow but works: replies that take longer than
/// the timeout to arrive, and what a listing leaves on the server.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the counters are package-internal
import 'package:dart_smb2/src/pool/worker.dart';
import 'package:test/test.dart';

import '_fixture.dart';

void main() {
  final scratch = Scratch('slow');
  late TcpProxy proxy;

  /// A listing and a file of about 400 KB, 4 seconds at [rate].
  const entries = 2000;
  const size = 400 * 1000;
  const rate = 100 * 1000;
  const timeout = Duration(seconds: 2);

  setUpAll(() {
    scratch.create();
    final dir = Directory(hostPath(scratch.path('many')))..createSync();
    for (var i = 0; i < entries; i++) {
      File('${dir.path}/${'$i'.padLeft(60, 'x')}').createSync();
    }
    File(hostPath(scratch.path('file'))).writeAsBytesSync(Uint8List(size));
  });
  tearDownAll(scratch.delete);
  proxyPerTest((p) => proxy = p);

  group('a reply that takes longer than the timeout to arrive', () {
    /// Runs [call] on a slow link, and checks that it neither lost its
    /// connection nor asked for the same bytes twice.
    Future<void> arrives(Future<int> Function(Smb2Pool pool) call) async {
      proxy.replyRate = rate;
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: timeout,
      );
      try {
        final spawns = Worker.debugSpawns;
        final before = proxy.receivedBytes;
        final wanted = await call(pool);
        expect(Worker.debugSpawns, spawns, reason: 'reconnected');
        expect(proxy.receivedBytes - before, lessThan(wanted * 3 ~/ 2));
      } finally {
        await pool.disconnect();
      }
    }

    test(
      'listDirectory',
      () => arrives((pool) async {
        expect(
          await pool.listDirectory(scratch.path('many')),
          hasLength(entries),
        );
        return entries * 200;
      }),
    );

    test(
      'readFile',
      () => arrives((pool) async {
        expect(await pool.readFile(scratch.path('file')), hasLength(size));
        return size;
      }),
    );

    test(
      'readFileRange',
      () => arrives((pool) async {
        final got = await pool.readFileRange(
          scratch.path('file'),
          length: size,
        );
        expect(got, hasLength(size));
        return size;
      }),
    );

    test(
      'readFromHandle',
      () => arrives((pool) async {
        final handle = await pool.openFile(scratch.path('file'));
        final got = await pool.readFromHandle(handle, length: size);
        expect(got, hasLength(size));
        await pool.closeHandle(handle);
        return size;
      }),
    );
  });

  test(
    'a call after a read given up on does not wait for the rest of it',
    () async {
      // 4 MB at this rate: more than 30 seconds.
      File(hostPath(scratch.path('big'))).writeAsBytesSync(Uint8List(4000000));
      proxy.replyRate = rate;
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 5),
      );
      try {
        final token = Smb2CancelToken();
        final read = expectLater(
          pool
              .streamFile(
                scratch.path('big'),
                chunkSize: 4000000,
                cancelToken: token,
              )
              .drain<void>(),
          throwsA(isA<Smb2Exception>()),
        );
        await Future<void>.delayed(const Duration(seconds: 1));
        token.cancel();
        await read;
        final clock = Stopwatch()..start();
        await pool.stat(seedFile);
        expect(clock.elapsed, lessThan(const Duration(seconds: 22)));
      } finally {
        await pool.disconnect();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('an upload that fails twice leaves no temporary file', () async {
    final local = File('${Directory.systemTemp.createTempSync('smb2').path}/up')
      ..writeAsBytesSync(Uint8List(3000000));
    addTearDown(() => local.parent.deleteSync(recursive: true));
    final dir = Directory(hostPath(scratch.path('up')))..createSync();
    final pool = await connectPool(
      workers: 3,
      host: proxy.host,
      timeout: const Duration(seconds: 1),
    );
    try {
      // The connections that carry its writes go silent but stay up, and
      // the removal takes another one.
      proxy.holdWrites = true;
      await expectLater(
        pool.uploadFile(local.path, scratch.path('up/file')),
        throwsA(isA<Smb2Exception>()),
      );
      await eventually(
        () => dir.listSync().isEmpty,
        limit: const Duration(seconds: 6),
      );
    } finally {
      await pool.disconnect();
    }
  });

  group('a directory listed', () {
    test('is read once, however large', () async {
      final dir = Directory(hostPath(scratch.path('huge')))..createSync();
      for (var i = 0; i < 12000; i++) {
        File('${dir.path}/${'$i'.padLeft(60, 'x')}').createSync();
      }
      final pool = await connectPool(workers: 1, host: proxy.host);
      try {
        final before = proxy.receivedBytes;
        expect(
          await pool.listDirectory(scratch.path('huge')),
          hasLength(12000),
        );
        // About 200 bytes an entry.
        expect(proxy.receivedBytes - before, lessThan(12000 * 240));
      } finally {
        await pool.disconnect();
      }
    });

    test('can be removed and made again at once, on any connection', () async {
      // The requests of one connection reach the server late, the close of
      // a listing among them.
      proxy.oneRequestDelay = const Duration(milliseconds: 100);
      final pool = await connectPool(workers: 3, host: proxy.host);
      try {
        for (var i = 0; i < 10; i++) {
          final dir = scratch.path('again');
          await pool.mkdir(dir);
          await Future.wait([
            pool.listDirectory(dir),
            if (i.isOdd) pool.stat(seedFile),
          ]);
          await pool.rmdir(dir);
          await pool.mkdir(dir);
          await pool.rmdir(dir);
        }
      } finally {
        await pool.disconnect();
      }
    });
  });
}
