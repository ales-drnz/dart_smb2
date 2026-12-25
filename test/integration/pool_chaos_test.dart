// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Random calls from eight lanes for CHAOS_SECONDS, while a chaos lane
/// drops and freezes the line (CHAOS_FAULTS=0 for none), seeded by
/// CHAOS_SEED. Reads are checked byte by byte, every error must be one a
/// fault or a cancel explains, nothing may hang, and at the end nothing is
/// left open on the workers or on the server. The resident memory and the
/// open descriptors are printed every 15 s. Skipped unless CHAOS_SECONDS
/// is set: it runs for minutes.
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the workers are package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '_fixture.dart';

final String? _seconds = Platform.environment['CHAOS_SECONDS'];
final int seconds = int.parse(_seconds ?? '0');
final bool faults = Platform.environment['CHAOS_FAULTS'] != '0';
final int seed0 = int.parse(Platform.environment['CHAOS_SEED'] ?? '1');

int byteAt(int file, int i) => (i * 31 + file * 7 + (i >> 13)) & 0xff;

Uint8List content(int file, int size) =>
    Uint8List.fromList(List.generate(size, (i) => byteAt(file, i)));

const sizes = [
  0,
  1,
  4095,
  70000,
  1024 * 1024 - 65536,
  1024 * 1024 + 13,
  3 * 1024 * 1024 + 7,
];

int rss() {
  final s = File('/proc/self/status').readAsLinesSync();
  return int.parse(
    s.firstWhere((l) => l.startsWith('VmRSS:')).split(RegExp(r'\s+'))[1],
  );
}

int fds() => Directory('/proc/self/fd').listSync().length;

void main() {
  final scratch = Scratch('chaos');
  final local = Directory.systemTemp.createTempSync('smb2_chaos');
  tearDownAll(() => local.deleteSync(recursive: true));
  setUpAll(scratch.create);
  tearDownAll(scratch.delete);

  test(
    'chaos',
    () async {
      final proxy = await TcpProxy.start();
      final pool = await connectPool(
        workers: 3,
        interactiveWorkers: 1,
        host: proxy.host,
        timeout: const Duration(seconds: 8),
      );
      final counts = <String, int>{};
      void count(String k) => counts[k] = (counts[k] ?? 0) + 1;
      final problems = <String>[];

      String f(int i) => scratch.path('f$i.bin');
      for (var i = 0; i < sizes.length; i++) {
        await pool.writeFile(f(i), content(i, sizes[i]));
      }

      const treeFiles = 90;
      final tree = scratch.path('tree');
      for (var d = 0; d < 3; d++) {
        await pool.mkdir('$tree/d$d', recursive: true);
      }
      for (var k = 0; k < treeFiles; k++) {
        await pool.writeFile('$tree/d${k % 3}/$k', content(300 + k, k * 500));
      }

      void check(String what, Uint8List got, int file, int offset, int len) {
        if (got.length != len) {
          problems.add('$what: length ${got.length} != $len (offset $offset)');
          return;
        }
        for (var i = 0; i < len; i++) {
          if (got[i] != byteAt(file, offset + i)) {
            problems.add('$what: byte ${offset + i} wrong');
            return;
          }
        }
      }

      // Errors a fault may cause.
      bool expected(Smb2Exception e) =>
          e.isCancelled ||
          e.isNetworkFailure ||
          e.type == Smb2ErrorType.timeout;

      var running = true;
      final started = DateTime.now();
      final rssStart = rss();
      final fdStart = fds();
      final samples = <String>[];

      Future<void> lane(int id) async {
        final r = Random(seed0 * 1000 + id);
        final mine = scratch.path('lane$id');
        var mineExists = false;
        while (running) {
          final file = r.nextInt(sizes.length);
          final size = sizes[file];
          Smb2CancelToken? token;
          if (r.nextInt(10) == 0) {
            token = Smb2CancelToken();
            final t = token;
            Timer(Duration(milliseconds: r.nextInt(30)), t.cancel);
          }
          final op = r.nextInt(14);
          final name = [
            'readFile',
            'range',
            'stream',
            'handle',
            'stat',
            'list',
            'write',
            'rename',
            'delete',
            'streamCancel',
            'openClose',
            'upload',
            'files',
            'tree',
          ][op];
          try {
            await () async {
              switch (op) {
                case 0:
                  check(
                    name,
                    await pool.readFile(f(file), cancelToken: token),
                    file,
                    0,
                    size,
                  );
                case 1:
                  final off = size == 0 ? 0 : r.nextInt(size + 10);
                  final len = r.nextInt(2 * 1024 * 1024);
                  final got = await pool.readFileRange(
                    f(file),
                    offset: off,
                    length: len,
                    cancelToken: token,
                  );
                  check(name, got, file, off, max(0, min(len, size - off)));
                case 2:
                  final start = size == 0 ? 0 : r.nextInt(size);
                  final end = r.nextBool()
                      ? null
                      : start + r.nextInt(size - start + 5);
                  final b = BytesBuilder(copy: false);
                  await for (final c in pool.streamFile(
                    f(file),
                    chunkSize: [4096, 65536, 262144, 1 << 20][r.nextInt(4)],
                    start: start,
                    end: end,
                    cancelToken: token,
                  )) {
                    b.add(c);
                  }
                  check(
                    name,
                    b.takeBytes(),
                    file,
                    start,
                    min(end ?? size, size) - start,
                  );
                case 3:
                  final h = await pool.openFile(f(file), cancelToken: token);
                  try {
                    for (var k = 0; k < 3; k++) {
                      final off = size == 0 ? 0 : r.nextInt(size);
                      final len = r.nextInt(300000);
                      final got = await pool.readFromHandle(
                        h,
                        offset: off,
                        length: len,
                        cancelToken: token,
                      );
                      check(name, got, file, off, max(0, min(len, size - off)));
                    }
                  } finally {
                    await pool.closeHandle(h);
                  }
                case 4:
                  final s = await pool.stat(f(file), cancelToken: token);
                  if (s.size != size) {
                    problems.add('stat size ${s.size} != $size');
                  }
                case 5:
                  final l = await pool.listDirectory(
                    scratch.dir,
                    cancelToken: token,
                  );
                  for (var i = 0; i < sizes.length; i++) {
                    if (!l.any((e) => e.name == 'f$i.bin')) {
                      problems.add('list misses f$i.bin');
                    }
                  }
                case 6:
                  final data = content(100 + id, r.nextInt(400000));
                  await pool.writeFile(mine, data, cancelToken: token);
                  mineExists = true;
                  check(
                    'readback',
                    await pool.readFile(mine),
                    100 + id,
                    0,
                    data.length,
                  );
                case 7:
                  if (!mineExists) return;
                  await pool.rename(mine, '$mine.r', cancelToken: token);
                  await pool.rename('$mine.r', mine, cancelToken: token);
                case 8:
                  if (!mineExists) return;
                  await pool.deleteFile(mine, cancelToken: token);
                  mineExists = false;
                  if (await pool.exists(mine)) {
                    problems.add('deleted file exists');
                  }
                case 9:
                  var n = 0;
                  final sub = pool
                      .streamFile(f(file), chunkSize: 65536)
                      .listen((_) => n++);
                  await Future<void>.delayed(
                    Duration(milliseconds: r.nextInt(40)),
                  );
                  await sub.cancel();
                case 10:
                  // The close goes behind the read in flight, unawaited, as
                  // a player that skips to the next track does.
                  final h = await pool.openFile(f(file), cancelToken: token);
                  final len = min(size, 100000);
                  final read = pool.readFromHandle(
                    h,
                    length: len,
                    cancelToken: token,
                  );
                  final closed = pool.closeHandle(h);
                  try {
                    check(name, await read, file, 0, len);
                  } finally {
                    await closed;
                  }
                case 11:
                  // Several writes in flight, a slice of a file's bytes.
                  final up = '$mine.up';
                  final len = min(size, 3 << 20);
                  final bytes = await pool.readFileRange(f(file), length: len);
                  check(name, bytes, file, 0, len);
                  await pool.streamWrite(
                    up,
                    Stream.fromIterable([
                      for (var i = 0; i < len; i += 300000)
                        bytes.sublist(i, min(len, i + 300000)),
                    ]),
                    cancelToken: token,
                  );
                  check(name, await pool.readFile(up), file, 0, len);
                case 12:
                  // A file of its own up and down, often in one request.
                  final here = '${local.path}/$id';
                  final len = r.nextInt(r.nextBool() ? 5000 : 2 << 20);
                  File(here).writeAsBytesSync(content(200 + id, len));
                  final there = '$mine.file';
                  if (r.nextBool()) {
                    await pool
                        .deleteFile(there)
                        .catchError(
                          (Object _) {},
                          test: (e) => e is Smb2Exception && e.isNotFound,
                        );
                  }
                  await pool.uploadFile(here, there, cancelToken: token);
                  await pool.downloadToFile(there, '$here.back');
                  check(
                    name,
                    File('$here.back').readAsBytesSync(),
                    200 + id,
                    0,
                    len,
                  );
                case 13:
                  // Copied and removed in batches.
                  final to = '$mine.tree';
                  await pool.copyTree(
                    tree,
                    to,
                    overwrite: true,
                    cancelToken: token,
                  );
                  final k = r.nextInt(treeFiles);
                  check(
                    name,
                    await pool.readFile('$to/d${k % 3}/$k'),
                    300 + k,
                    0,
                    k * 500,
                  );
                  await pool.rmdir(to, recursive: true);
                  if (await pool.exists(to)) problems.add('tree still there');
              }
            }().timeout(const Duration(seconds: 90));
            count('$name ok');
          } on TimeoutException {
            problems.add('$name HUNG (> 90 s)');
          } on Smb2Exception catch (e) {
            if (expected(e)) {
              count('$name ${e.isCancelled ? 'cancelled' : 'net'}');
              // A failed rename/write/delete leaves the lane's file unknown.
              if (op >= 6 && op <= 8) {
                try {
                  mineExists = await pool.exists(mine);
                  if (await pool.exists('$mine.r')) {
                    await pool.rename('$mine.r', mine, overwrite: true);
                    mineExists = true;
                  }
                } on Smb2Exception catch (_) {
                  mineExists = false;
                }
              }
            } else if ((op == 7 || op == 8) && e.isNotFound) {
              // A verified rename/delete after a fault may find it moved.
              count('$name notFound-after-fault');
              mineExists = await pool.exists(mine).catchError((_) => false);
            } else {
              problems.add('$name: unexpected $e');
            }
          } catch (e, st) {
            problems.add('$name: non-Smb2 error $e\n$st');
          }
        }
      }

      Future<void> chaos() async {
        final r = Random(seed0);
        while (running) {
          await Future<void>.delayed(
            Duration(milliseconds: 1500 + r.nextInt(4000)),
          );
          if (!running || !faults) continue;
          switch (r.nextInt(3)) {
            case 0:
              proxy.drop();
              count('fault drop');
            case 1:
              proxy.freeze();
              count('fault freeze');
              await Future<void>.delayed(
                Duration(milliseconds: 300 + r.nextInt(3000)),
              );
              proxy.thaw();
            default:
          }
        }
      }

      Future<void> sampler() async {
        while (running) {
          await Future<void>.delayed(const Duration(seconds: 15));
          samples.add(
            't=${DateTime.now().difference(started).inSeconds}s '
            'rss=${rss() ~/ 1024}MiB fds=${fds()}',
          );
        }
      }

      final lanes = [for (var i = 0; i < 8; i++) lane(i), chaos(), sampler()];
      await Future<void>.delayed(Duration(seconds: seconds));
      running = false;
      await Future.wait(lanes);
      proxy.thaw();

      // Everything still works, and nothing is left open.
      for (var i = 0; i < sizes.length; i++) {
        check('final', await pool.readFile(f(i)), i, 0, sizes[i]);
      }
      await eventually(() async {
        for (final w in poolWorkers(pool)) {
          if (w.load != 0 || await w.handleCount() != 0) return false;
        }
        return true;
      }, limit: const Duration(seconds: 30));
      await pool.disconnect();
      await proxy.close();
      final left = await connectPool(workers: 1);
      for (final e in await left.listDirectory(scratch.dir)) {
        if (e.name.contains('.part')) problems.add('left ${e.name}');
      }
      await left.disconnect();
      final status = await Process.run('docker', [
        'exec',
        containerName,
        'smbstatus',
        '-L',
      ]);
      final open = '${status.stdout}'
          .split('\n')
          .where((l) => l.contains(scratch.dir))
          .length;

      print(
        'counts: ${(counts.entries.toList()..sort((a, b) => a.key.compareTo(b.key))).map((e) => '${e.key}=${e.value}').join(', ')}',
      );
      print('rss start ${rssStart ~/ 1024}MiB, fds start $fdStart');
      samples.forEach(print);
      print('server opens left: $open');
      expect(problems, isEmpty, reason: problems.take(20).join('\n'));
      expect(open, 0);
    },
    timeout: const Timeout(Duration(minutes: 60)),
    tags: 'samba-only',
    skip: _seconds == null ? 'set CHAOS_SECONDS to run it' : false,
  );
}
