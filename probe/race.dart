// The probe of the changes made right after a read of the same path.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';

import '../test/integration/_fixture.dart';

const big = 6 << 20;
final a = Uint8List(big)..fillRange(0, big, 0x41);
final b = Uint8List(big)..fillRange(0, big, 0x42);
final small = Uint8List(16384)..fillRange(0, 16384, 0x41);
late Directory tmp;

typedef Read = Future<Object?> Function(Smb2Pool p, String f, Smb2CancelToken t);
final reads = <String, Read>{
  'readFile16K': (p, f, t) => p.readFile(f, cancelToken: t),
  'readFile6M': (p, f, t) => p.readFile(f, cancelToken: t),
  'readRange4M': (p, f, t) => p.readFileRange(f, offset: 1000, length: 4 << 20, cancelToken: t),
  'openFile': (p, f, t) async => (await p.openFile(f, cancelToken: t)).close(),
  'streamToken': (p, f, t) => p.streamFile(f, chunkSize: 1 << 20, cancelToken: t).drain<void>(),
  'streamSub': (p, f, t) {
    final done = Completer<void>();
    final sub = p.streamFile(f, chunkSize: 1 << 20).listen((_) {}, onDone: () { if (!done.isCompleted) done.complete(); }, onError: (Object e) { if (!done.isCompleted) done.completeError(e); });
    t.register(() {
      sub.cancel().whenComplete(() { if (!done.isCompleted) done.complete(); });
    });
    return done.future;
  },
  'download': (p, f, t) => p.downloadToFile(f, '${tmp.path}/d', chunkSize: 1 << 20, cancelToken: t),
  'readChunks': (p, f, t) => p.readChunks(f, (_) {}, chunkSize: 1 << 20, cancelToken: t),
  'withFile': (p, f, t) => p.withFile<void>(f, (x) async {
    for (var o = 0; o < big; o += 1 << 20) { await x.read(offset: o, length: 1 << 20); }
  }, cancelToken: t),
};
typedef Change = Future<void> Function(Smb2Pool p, String f);
final changes = <String, Change>{
  'delete': (p, f) => p.deleteFile(f),
  'rename': (p, f) => p.rename(f, '$f.to'),
  'renameOver': (p, f) => p.rename('$f.other', f, overwrite: true),
  'writeFile': (p, f) => p.writeFile(f, b),
  'truncate': (p, f) => p.truncate(f, 100),
  'streamWrite': (p, f) => p.streamWrite(f, Stream.fromIterable([b])),
  'upload': (p, f) => p.uploadFile('${tmp.path}/up', f),
};

Future<void> main(List<String> args) async {
  tmp = Directory.systemTemp.createTempSync('race');
  File('${tmp.path}/up').writeAsBytesSync(b);
  final reps = int.parse(args.elementAtOrNull(0) ?? '6');
  final only = args.elementAtOrNull(1);
  final scratch = Scratch('race')..create();
  final client = connectClient();
  var n = 0;
  for (final delay in [0, 10]) {
    final proxy = await TcpProxy.start()..requestDelay = Duration(milliseconds: delay);
    for (final lanes in [(5, 1), (1, 0)]) {
      final pool = await connectPool(
        workers: pipelinedRun && lanes.$1 == 5 ? 4 : lanes.$1,
        interactiveWorkers: pipelinedRun ? 0 : lanes.$2,
        host: delay == 0 ? null : proxy.host,
      );
      for (final kind in ['awaited', 'sameTurn', 'notCancelled']) {
        if (only == 'kept') continue;
        if (only == 'cancelled' ? kind == 'notCancelled' : only != null && kind != only) continue;
        for (final r in reads.entries) {
          final row = <String>[];
          for (final c in changes.entries) {
            var used = 0, other = 0, mixed = 0, slow = 0;
            String? what;
            for (var i = 0; i < reps; i++) {
              final f = scratch.path('f${n++}');
              final data = r.key == 'readFile16K' ? small : a;
              client.writeFile(f, data);
              if (c.key == 'renameOver') client.writeFile('$f.other', small);
              final t = Smb2CancelToken();
              Object? readError;
              final read = r.value(pool, f, t).then<Object?>((v) => v, onError: (Object e) { readError = e; return null; });
              await Future<void>.delayed(Duration(milliseconds: [0, 2, 5, 12, 25, 40][i % 6]));
              if (kind != 'notCancelled') t.cancel();
              if (kind == 'awaited') await read;
              final clock = Stopwatch()..start();
              try {
                await c.value(pool, f);
              } on Smb2Exception catch (e) {
                e.type == Smb2ErrorType.inUse ? used++ : other++;
                if (e.type != Smb2ErrorType.inUse) what = e.type.name;
              }
              if (clock.elapsedMilliseconds > slow) slow = clock.elapsedMilliseconds;
              final got = await read;
              if (got is Uint8List && got.isNotEmpty) {
                if (got.any((x) => x != got.first)) mixed++;
              } else if (kind == 'notCancelled' && readError != null) {
                what ??= 'read: ${readError is Smb2Exception ? (readError! as Smb2Exception).type.name : readError}';
              }
              for (final x in [f, '$f.to', '$f.other']) {
                for (var k = 0; k < 40; k++) {
                  try { client.deleteFile(x); break; } on Smb2Exception catch (e) {
                    if (e.isNotFound) break;
                    if (k == 39) stdout.writeln('LEFT OPEN $kind ${r.key} ${c.key} $e');
                    await Future<void>.delayed(const Duration(milliseconds: 25));
                    if (k == 20) await Future.wait([for (var q = 0; q < 8; q++) pool.stat('')]);
                  }
                }
              }
            }
            row.add('${c.key}:$used${other > 0 ? '+$other!' : ''}${mixed > 0 ? ' mixed$mixed' : ''}/${slow}ms${what == null ? '' : ' [$what]'}');
          }
          stdout.writeln('RACE pipe=$pipelinedRun rtt=$delay w=${pool.workerCount} $kind ${r.key} | ${row.join(' | ')}');
        }
      }
      // A file left open by a cancelled open, on a pool that then rests.
      // What a server keeps open of a read cancelled at each moment.
      for (final r in reads.entries.take(4)) {
        final open = <String>[];
        for (var i = 0; i < 12; i++) {
          final f = scratch.path('k${n++}');
          client.writeFile(f, r.key == 'readFile16K' ? small : a);
          final t = Smb2CancelToken();
          final o = r.value(pool, f, t).then<void>((_) {}, onError: (_) {});
          await Future<void>.delayed(Duration(microseconds: i * (delay == 0 ? 300 : 2000)));
          t.cancel();
          await o;
          final clock = Stopwatch()..start();
          while (true) {
            try { client.deleteFile(f); break; } on Smb2Exception catch (e) {
              if (e.isNotFound) break;
              if (clock.elapsedMilliseconds > 3000) { open.add('$i:3s+'); break; }
              await Future<void>.delayed(const Duration(milliseconds: 100));
              await Future.wait([for (var q = 0; q < 10; q++) pool.stat('')]);
            }
          }
          if (clock.elapsedMilliseconds > 150 && clock.elapsedMilliseconds < 3000) open.add('$i:${clock.elapsedMilliseconds}ms');
        }
        stdout.writeln('RACE pipe=$pipelinedRun rtt=$delay w=${pool.workerCount} kept open after a cancelled ${r.key}, though the pool goes on: $open');
      }
      for (final wait in [100, 3000]) {
        final f = scratch.path('idle$n${n++}');
        client.writeFile(f, small);
        final t = Smb2CancelToken();
        final o = pool.openFile(f, cancelToken: t)..ignore();
        await Future<void>.delayed(Duration(milliseconds: delay == 0 ? 0 : 5));
        t.cancel();
        await o.then<void>((_) {}, onError: (_) {});
        await Future<void>.delayed(Duration(milliseconds: wait));
        var res = 'free';
        try { client.deleteFile(f); } on Smb2Exception catch (e) { res = e.type.name; }
        stdout.writeln('RACE pipe=$pipelinedRun rtt=$delay w=${pool.workerCount} rest ${wait}ms, another client deletes: $res');
      }
      // A directory whose listing was cancelled.
      for (final kind in ['awaited', 'sameTurn']) {
        var bad = 0;
        for (var i = 0; i < 12; i++) {
          final d = scratch.path('d${n++}');
          client.mkdir(d);
          final t = Smb2CancelToken();
          final l = pool.listDirectory(d, cancelToken: t)..ignore();
          await Future<void>.delayed(Duration(milliseconds: i));
          t.cancel();
          if (kind == 'awaited') await l.then<void>((_) {}, onError: (_) {});
          try { await pool.rename(d, '$d.to'); } on Smb2Exception catch (e) { bad++; if (e.type != Smb2ErrorType.inUse) stdout.writeln(e); }
        }
        stdout.writeln('RACE pipe=$pipelinedRun rtt=$delay w=${pool.workerCount} $kind listing, rename: $bad of 12');
      }
      await pool.disconnect();
    }
    await proxy.close();
  }
  client.disconnect();
  exit(0);
}
