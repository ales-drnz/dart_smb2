// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// A change to a path right after a call on it that was cancelled: it goes to
/// another worker, and must not find the file still open.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

typedef _Call =
    Future<Object?> Function(Smb2Pool pool, String path, Smb2CancelToken token);

void main() {
  const size = 4 * 1024 * 1024;
  const chunk = 512 * 1024;
  final scratch = Scratch('cancel_change');
  final local = Directory.systemTemp.createTempSync('dart_smb2_');
  late TcpProxy proxy;
  var files = 0;

  setUpAll(scratch.create);
  tearDownAll(() {
    scratch.delete();
    local.deleteSync(recursive: true);
  });
  proxyPerTest((p) => proxy = p);

  final calls = <String, _Call>{
    'readFile': (pool, path, token) => pool.readFile(path, cancelToken: token),
    'readFileRange': (pool, path, token) =>
        pool.readFileRange(path, offset: 10, length: chunk, cancelToken: token),
    'openFile': (pool, path, token) async =>
        (await pool.openFile(path, cancelToken: token)).close(),
    'streamFile': (pool, path, token) => pool
        .streamFile(path, chunkSize: chunk, cancelToken: token)
        .drain<void>(),
    'a stream left': (pool, path, token) {
      final left = Completer<void>();
      final sub = pool.streamFile(path, chunkSize: chunk).listen((_) {});
      // It ends with no error of its own.
      token.register(() async {
        await sub.cancel();
        left.completeError(
          const Smb2Exception('Left', type: Smb2ErrorType.cancelled),
        );
      });
      return left.future;
    },
    'readChunks': (pool, path, token) =>
        pool.readChunks(path, (_) {}, chunkSize: chunk, cancelToken: token),
    'downloadToFile': (pool, path, token) => pool.downloadToFile(
      path,
      '${local.path}/download.bin',
      chunkSize: chunk,
      cancelToken: token,
    ),
    'withFile': (pool, path, token) => pool.withFile<void>(path, (file) async {
      for (var at = 0; at < size; at += chunk) {
        await file.read(offset: at, length: chunk);
      }
    }, cancelToken: token),
    'openFileWrite': (pool, path, token) async =>
        (await pool.openFileWrite(path, cancelToken: token)).close(),
    'streamWrite': (pool, path, token) => pool.streamWrite(
      path,
      Stream.fromIterable([for (var i = 0; i < 8; i++) Uint8List(chunk)]),
      cancelToken: token,
    ),
  };

  final changes = <String, Future<void> Function(Smb2Pool pool, String path)>{
    'delete': (pool, path) => pool.deleteFile(path),
    'rename': (pool, path) => pool.rename(path, '$path.moved'),
    'replace': (pool, path) => pool.rename('$path.new', path, overwrite: true),
    'writeFile': (pool, path) => pool.writeFile(path, Uint8List(16)),
    'streamWrite': (pool, path) =>
        pool.streamWrite(path, Stream.value(Uint8List(16))),
    'truncate': (pool, path) => pool.truncate(path, 16),
  };

  /// Cancels [call] at one moment after the other of its first round trips,
  /// each time with one of the [changes] to its file right after: once it has
  /// ended with [awaited], else at once.
  Future<void> changesAfter(_Call call, {required bool awaited}) async {
    proxy.requestDelay = const Duration(milliseconds: 10);
    final pool = await connectPool(workers: 3, host: proxy.host);
    final direct = await connectPool(workers: 1);
    final failed = <String>[];
    var cancelled = 0;
    try {
      for (var ms = 0; ms < 60; ms += 6) {
        for (final MapEntry(key: name, value: change) in changes.entries) {
          final path = scratch.path('changed_${files++}.bin');
          await direct.writeFile(path, Uint8List(size));
          await direct.writeFile('$path.new', Uint8List(16));
          final token = Smb2CancelToken();
          final running = call(pool, path, token).then<void>(
            (_) {},
            onError: (Object e) {
              if (e is Smb2Exception && e.isCancelled) cancelled++;
            },
          );
          await Future<void>.delayed(Duration(milliseconds: ms));
          token.cancel();
          if (awaited) await running;
          try {
            await change(pool, path);
          } on Smb2Exception catch (e) {
            failed.add('$name at $ms ms: ${e.type}');
          }
          await running;
        }
      }
    } finally {
      await pool.disconnect();
      await direct.disconnect();
    }
    expect(failed, isEmpty);
    expect(cancelled, isPositive, reason: 'every call ended by itself');
  }

  group('a change right after', () {
    for (final MapEntry(key: name, value: read) in calls.entries) {
      test('$name that was cancelled', () async {
        await changesAfter(read, awaited: true);
      });
      test('the cancel of $name, not waited for', () async {
        await changesAfter(read, awaited: false);
      });
    }

    test('a cancelled listing of the directory', () async {
      proxy.requestDelay = const Duration(milliseconds: 10);
      final pool = await connectPool(workers: 3, host: proxy.host);
      try {
        for (var ms = 0; ms < 40; ms += 4) {
          final dir = scratch.path('listed_$ms');
          await pool.mkdir(dir);
          final token = Smb2CancelToken();
          final listing = pool.listDirectory(dir, cancelToken: token)..ignore();
          await Future<void>.delayed(Duration(milliseconds: ms));
          token.cancel();
          await pool.rename(dir, '$dir.moved');
          await listing.then<void>((_) {}, onError: (Object _) {});
          await pool.rmdir('$dir.moved');
        }
      } finally {
        await pool.disconnect();
      }
    });
  });

  test('a file left open by an idle worker is closed for a change', () async {
    // A sync worker cut short in the middle of an open reads the reply, and
    // closes the file, with its next call: here nothing has made it one yet.
    proxy.requestDelay = const Duration(milliseconds: 20);
    final pool = await connectPool(interactiveWorkers: 1, host: proxy.host);
    try {
      final path = scratch.path('left_open.bin');
      await pool.writeFile(path, Uint8List(1024));
      final token = Smb2CancelToken();
      final opening = pool.openFile(path, cancelToken: token)..ignore();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      token.cancel();
      await expectLater(opening, throwsType(Smb2ErrorType.cancelled));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pool.deleteFile(path);
      expect(await pool.exists(path), isFalse);
    } finally {
      await pool.disconnect();
    }
  });

  test('a file left open by an idle worker is closed for others', () async {
    proxy.requestDelay = const Duration(milliseconds: 20);
    final pool = await connectPool(workers: 1, host: proxy.host);
    final other = connectClient();
    try {
      final path = scratch.path('left_open_others.bin');
      other.writeFile(path, Uint8List(1024));
      final token = Smb2CancelToken();
      final opening = pool.openFile(path, cancelToken: token)..ignore();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      token.cancel();
      await expectLater(opening, throwsType(Smb2ErrorType.cancelled));
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      other.deleteFile(path);
    } finally {
      other.disconnect();
      await pool.disconnect();
    }
  });

  test('a call right after a cancelled read has no echo before it', () async {
    proxy.requestDelay = const Duration(milliseconds: 20);
    final pool = await connectPool(workers: 1, host: proxy.host);
    try {
      final path = scratch.path('no_echo.bin');
      await pool.writeFile(path, Uint8List(1024));
      final probes = Smb2Pool.debugProbes;
      for (var i = 0; i < 5; i++) {
        final token = Smb2CancelToken();
        final opening = pool.openFile(path, cancelToken: token)..ignore();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        token.cancel();
        await expectLater(opening, throwsType(Smb2ErrorType.cancelled));
        await pool.stat(path);
      }
      expect(Smb2Pool.debugProbes, probes);
    } finally {
      await pool.disconnect();
    }
  });

  test('a change does not wait for ever for a read that hangs', () async {
    // The read goes to the second worker, the change to the interactive one.
    final pool = await connectPool(interactiveWorkers: 1);
    try {
      final path = scratch.path('hung.bin');
      await pool.writeFile(path, Uint8List(1024));
      await poolWorkers(pool).last.hangNext();
      final token = Smb2CancelToken();
      final read = pool.readFile(path, cancelToken: token)..ignore();
      await pumpEventQueue();
      token.cancel();
      await expectLater(read, throwsType(Smb2ErrorType.cancelled));
      final clock = Stopwatch()..start();
      await pool.truncate(path, 10);
      expect(clock.elapsed, lessThan(const Duration(seconds: 7)));
      // The next does not wait again.
      clock.reset();
      await pool.deleteFile(path);
      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
    } finally {
      await pool.disconnect();
    }
  });

  test('a read under way that nobody cancelled holds no change', () async {
    final pool = await connectPool(interactiveWorkers: 1);
    try {
      final path = scratch.path('busy.bin');
      await pool.writeFile(path, Uint8List(1024));
      await poolWorkers(pool).last.hangNext();
      pool.readFile(path).ignore();
      final clock = Stopwatch()..start();
      await pool.deleteFile(path);
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    } finally {
      await pool.disconnect();
    }
  });
}
