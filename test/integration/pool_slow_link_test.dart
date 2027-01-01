// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The pool on a link that is slow but works: replies that take longer than
/// the timeout to arrive, and what a failure leaves on the server.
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

  test(
    'a directory just listed can be removed and made again at once',
    () async {
      // The requests of one connection reach the server late.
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
    },
  );

  for (final (what, read) in [
    ('files', (Smb2Pool pool, String path) => pool.readFile(path)),
    (
      'a handle',
      (Smb2Pool pool, String path) async =>
          (await pool.openFile(path)).read(length: 1 << 23),
    ),
  ]) {
    test('a disconnect that gives up on reads of $what ends them', () async {
      final path = scratch.path('left');
      File(hostPath(path)).writeAsBytesSync(Uint8List(1 << 23));
      proxy.replyRate = 5 * rate;
      final pool = await connectPool(
        workers: 1,
        host: proxy.host,
        pipelined: true,
      );
      final bytes = read(pool, path)..ignore();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final clock = Stopwatch()..start();
      await pool.disconnect();
      expect(clock.elapsed, lessThan(const Duration(seconds: 6)));
      await expectLater(
        bytes,
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.type,
            'type',
            Smb2ErrorType.connection,
          ),
        ),
      );
      // Nothing holds the file open any more.
      final other = await connectPool(workers: 1);
      try {
        await other.deleteFile(path);
      } finally {
        await other.disconnect();
      }
    });
  }

  test('a disconnect that gives up on writeFile ends it', () async {
    // Each request of the write takes a second and a half to be there.
    proxy.requestDelay = const Duration(milliseconds: 1500);
    final pool = await connectPool(
      workers: 1,
      host: proxy.host,
      pipelined: true,
      timeout: const Duration(seconds: 30),
    );
    const all = 96 << 20;
    final path = scratch.path('given_up');
    final write = pool.writeFile(path, Uint8List(all))..ignore();
    await Future<void>.delayed(const Duration(seconds: 2));
    await pool.disconnect();
    await expectLater(write, throwsA(isA<Smb2Exception>()));
    // The request on its way may still land, and no other after it.
    await Future<void>.delayed(const Duration(seconds: 4));
    final size = File(hostPath(path)).lengthSync();
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(File(hostPath(path)).lengthSync(), size);
    expect(size, lessThan(all));
    final other = await connectPool(workers: 1);
    try {
      await other.deleteFile(path);
    } finally {
      await other.disconnect();
    }
  });

  test('a removal that fails again and again does not reconnect without '
      'end', () async {
    final local = File('${Directory.systemTemp.createTempSync('smb2').path}/up')
      ..writeAsBytesSync(Uint8List(3000000));
    addTearDown(() => local.parent.deleteSync(recursive: true));
    final pool = await connectPool(workers: 1, host: proxy.host);
    try {
      // The server drops the line at the data of a write, and from then on
      // at every request that names the temporary file.
      final name = [
        for (final c in '.part-'.codeUnits) ...[c, 0],
      ];
      var broken = false;
      proxy.onRequest = (data) {
        if (data.length > 8000) broken = true;
        if (broken && (data.length > 8000 || _contains(data, name))) {
          Timer.run(proxy.drop);
        }
      };
      await expectLater(
        pool.uploadFile(local.path, scratch.path('never')),
        throwsA(isA<Smb2Exception>()),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      final before = Worker.debugSpawns;
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(Worker.debugSpawns - before, lessThan(5));
    } finally {
      proxy.onRequest = null;
      await pool.disconnect();
    }
  });
}

bool _contains(List<int> data, List<int> what) {
  for (var i = 0; i + what.length <= data.length; i++) {
    var k = 0;
    while (k < what.length && data[i + k] == what[k]) {
      k++;
    }
    if (k == what.length) return true;
  }
  return false;
}
