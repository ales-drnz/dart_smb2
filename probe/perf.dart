// One pool, driven over stdin by run.py: "<test> <warm 0|1>" runs one
// repetition and answers with a JSON line. Public API only.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:ffi/ffi.dart';

const kib = 1024, mib = 1024 * 1024;

typedef _ClockC = Int32 Function(Int32, Pointer<Int64>);
typedef _ClockD = int Function(int, Pointer<Int64>);
late final _clock = DynamicLibrary.process().lookupFunction<_ClockC, _ClockD>('clock_gettime');
final _ts = calloc<Int64>(2);
var _fake = 0.0;
double cpuMs() {
  if (Platform.isWindows) return ++_fake;
  _clock(2, _ts); // CLOCK_PROCESS_CPUTIME_ID
  return _ts[0] * 1e3 + _ts[1] / 1e6;
}

int _status(String key) => Platform.isWindows ? 0 : int.parse(RegExp('$key:\\s+(\\d+)').firstMatch(File('/proc/self/status').readAsStringSync())!.group(1)!);
void resetPeak() {
  if (!Platform.isWindows) File('/proc/self/clear_refs').writeAsStringSync('5', mode: FileMode.writeOnly);
}

Uint8List pattern(int n) {
  final d = Uint8List(n);
  for (var i = 0; i < n; i++) {
    d[i] = (i * 31 >> 3) ^ (i >> 11);
  }
  return d;
}

final data = pattern(20 * mib);
late final Smb2Pool p, admin;
late final Directory tmp;
late final String root;
late final Duration settle;
late final Future<String> other = () async {
  final e = await admin.listDirectory('perf');
  return 'perf/${e.map((d) => d.name).firstWhere((n) => n != '$pid' && int.tryParse(n) != null)}';
}();
var seq = 0;
String fresh(String x) => '$root/$x${seq++}';

Stream<Uint8List> pieces(int total, int size) async* {
  for (var at = 0; at < total; at += size) {
    yield Uint8List.sublistView(data, at, at + size > total ? total : at + size);
  }
}

Stream<Uint8List> paced(int total, int size, Duration every) async* {
  final sw = Stopwatch()..start();
  var i = 0;
  await for (final c in pieces(total, size)) {
    final wait = every * i++ - sw.elapsed;
    if (wait > Duration.zero) await Future<void>.delayed(wait);
    yield c;
  }
}

Future<void> drain(String path, int want, [Smb2Pool? pool]) async {
  var n = 0;
  await for (final c in (pool ?? p).streamFile(path)) {
    n += c.length;
  }
  if (n != want) throw 'streamFile $path: $n of $want';
}

Future<void> same(String path, int want) async {
  final b = await admin.readFile(path);
  if (b.length != want) throw '$path: ${b.length} of $want';
  for (var i = 0; i < want; i++) {
    if (b[i] != data[i]) throw '$path: byte $i';
  }
}

/// [pre] and [post] are not timed; [inner] timed calls each repetition.
class T {
  T(this.run, {this.pre, this.post, this.inner = 1});
  final Future<void> Function(String x) run;
  final Future<void> Function(String x)? pre, post;
  final int inner;
}

Future<void> check(int got, int want) async {
  if (got != want) throw 'returned $got of $want';
}

T write(int total, Stream<Uint8List> Function() src, {int inner = 1}) => T(
  (x) async => check(await p.streamWrite(x, src()), total),
  post: (x) async {
    if ((await admin.stat(x)).size != total) throw 'size';
    if (warm) await same(x, total);
    await admin.deleteFile(x);
  },
  inner: inner,
);
T copy(int size, {bool over = false, int inner = 1}) => T(
  (x) async => check(await p.copy('$root/s$size', x, overwrite: over), size),
  pre: over ? (x) => admin.writeFile(x, Uint8List(100)) : null,
  post: (x) async {
    if (warm) await same(x, size);
    await admin.deleteFile(x);
  },
  inner: inner,
);
Future<void> dup(String x, int size) => admin.writeFile(x, Uint8List.sublistView(data, 0, size));

Future<void> fails(Future<void> f) async {
  try {
    await f;
  } on Smb2Exception {
    return;
  }
  throw 'did not fail';
}

/// [call] timed behind a transfer of 20 MiB that has been going for a while.
T during(Future<void> Function(String x) call, {bool up = false, bool file = false, int wait = 250, Future<void> Function(Smb2CancelToken k)? behind}) {
  Future<void>? t;
  final stop = <Smb2CancelToken>[];
  return T((x) => call(x), pre: (x) async {
    final k = Smb2CancelToken();
    stop.add(k);
    t = (behind != null ? behind(k) : up ? p.uploadFile('${tmp.path}/s20', '$x.up', cancelToken: k) : file ? p.readFile('$root/s${20 * mib}', cancelToken: k).then<void>((_) {}) : p.streamFile('$root/s${20 * mib}', cancelToken: k).drain<void>()).then<void>((_) {}, onError: (_) {});
    await Future<void>.delayed(Duration(milliseconds: wait));
  }, post: (x) async {
    stop.removeLast().cancel();
    await t;
    if (up) {
      try {
        await admin.deleteFile('$x.up');
      } on Smb2Exception {/* cancelled in time */}
    }
  }, inner: 4);
}

late Smb2CancelToken _behind;
late Future<void> _behindDone;
Smb2Pool? _spare;
Smb2PoolHandle? _h;
Future<void> whole(String path, int size) async {
  final b = await p.readFile(path);
  if (b.length != size) throw '$path: ${b.length} of $size';
  for (var i = 0; i < size; i++) {
    if (b[i] != data[i]) throw '$path: byte $i';
  }
}

var warm = false;
Smb2Pool? _idlePool;
late final Future<Smb2Pool> Function(Duration) connectIdle;

late final Map<String, T> tests = {
  // base: what the study measured
  'sw_openread_8m': write(8 * mib, () => File('${tmp.path}/s8').openRead().map((c) => c is Uint8List ? c : Uint8List.fromList(c))),
  'sf_16k': T((x) => drain('$root/s${16 * kib}', 16 * kib), inner: 4),
  'sf_1m': T((x) => drain('$root/s$mib', mib), inner: 2),
  'copy_20k': copy(20 * kib, inner: 3),
  'mkdir_1new': T((x) => p.mkdir(x, recursive: true), post: (x) => admin.rmdir(x), inner: 3),
  // write
  'sw_1m_pieces_8m': write(8 * mib, () => pieces(8 * mib, mib)),
  'sw_100b_x60': write(6000, () => pieces(6000, 100)),
  'sw_4k_x64': write(256 * kib, () => pieces(256 * kib, 4 * kib)),
  'sw_one_100b': write(100, () => pieces(100, 100), inner: 3),
  'sw_one_20k': write(20 * kib, () => pieces(20 * kib, 20 * kib), inner: 3),
  'sw_one_1m': write(mib, () => pieces(mib, mib)),
  'sw_one_5m': write(5 * mib, () => pieces(5 * mib, 5 * mib)),
  'sw_paced_16k_2ms': write(mib, () => paced(mib, 16 * kib, const Duration(milliseconds: 2))),
  // seq: work right behind a streamFile, whose close is now in the background
  'sf16k_then_stat': T((x) async {
    await drain('$root/s${16 * kib}', 16 * kib);
    await p.stat('$root/s$mib');
  }, inner: 3),
  'sf16k_then_sf16k': T((x) async {
    await drain('$root/s${16 * kib}', 16 * kib);
    await drain('$root/s${20 * kib}', 20 * kib);
  }, inner: 3),
  'sf16k_then_delete': T((x) async {
    await drain(x, 16 * kib);
    await p.deleteFile(x);
  }, pre: (x) => dup(x, 16 * kib), inner: 3),
  'sf16k_then_rewrite': T((x) async {
    await drain(x, 16 * kib);
    await p.writeFile(x, Uint8List(1000));
  }, pre: (x) => dup(x, 16 * kib), post: (x) => admin.deleteFile(x), inner: 3),
  'sf1m_then_stat': T((x) async {
    await drain('$root/s$mib', mib);
    await p.stat('$root/s${16 * kib}');
  }, inner: 2),
  'sf16k_x20_serial': T((x) async {
    for (var i = 0; i < 20; i++) {
      await drain('$root/s${16 * kib}', 16 * kib);
    }
  }),
  'sf16k_x20_together': T((x) => Future.wait([for (var i = 0; i < 20; i++) drain('$root/s${16 * kib}', 16 * kib)])),
  // big
  'upload_20m': T((x) async => check(await p.uploadFile('${tmp.path}/s20', x), 20 * mib), post: (x) async {
    if (warm) await same(x, 20 * mib);
    await admin.deleteFile(x);
  }),
  'download_20m': T((x) async => check(await p.downloadToFile('$root/s${20 * mib}', '${tmp.path}/d'), 20 * mib), post: (x) async {
    if (warm) {
      final b = File('${tmp.path}/d').readAsBytesSync();
      for (var i = 0; i < b.length; i++) {
        if (b[i] != data[i]) throw 'download byte $i';
      }
    }
    File('${tmp.path}/d').deleteSync();
  }),
  // tree
  'copy_1m': copy(mib, inner: 2),
  'copy_5m': copy(5 * mib, inner: 2),
  'copy_20k_over': copy(20 * kib, over: true, inner: 3),
  'copytree_50': T((x) => p.copyTree('$root/tree', x), post: (x) async {
    if ((await admin.listDirectory(x)).length != 50) throw 'copyTree';
    await admin.rmdir(x, recursive: true);
  }),
  'mkdir_3new': T((x) => p.mkdir('$x/a/b', recursive: true), post: (x) => admin.rmdir(x, recursive: true), inner: 3),
  'mkdir_there': T((x) => p.mkdir('$root/deep/a/b', recursive: true), inner: 3),
  // real: what an app does
  'connect_ls': T((x) async {
    final q = await connectIdle(const Duration(minutes: 1));
    if ((await q.listDirectory('$root/album')).length != 12) throw 'ls';
    _spare = q;
  }, post: (x) => _spare!.disconnect(), inner: 2),
  'ls_12': T((x) => p.listDirectory('$root/album'), inner: 4),
  'ls_1000': T((x) async {
    if ((await p.listDirectory('$root/big')).length != 1000) throw 'ls';
  }, inner: 3),
  'ls_covers12': T((x) async {
    final l = await p.listDirectory('$root/album');
    await Future.wait([for (final e in l) p.readFile('$root/album/${e.name}')]);
  }, inner: 3),
  'tags_x12': T((x) => Future.wait([for (var i = 0; i < 12; i++) p.withFile('$root/s${5 * mib}', (f) => f.read(length: 64 * kib))]), inner: 2),
  'video_start': T((x) async {
    final (h, size) = await p.openFileWithSize('$root/s${20 * mib}');
    await p.readFromHandle(h, offset: 0, length: 64 * kib);
    await p.readFromHandle(h, offset: size - 64 * kib, length: 64 * kib);
    await p.readFromHandle(h, offset: 64 * kib, length: mib);
    await p.closeHandle(h);
  }, inner: 2),
  'seek_256k': T((x) async => await p.readFromHandle(_h!, offset: (seq * 7919 % 70) * 256 * kib, length: 256 * kib), pre: (x) async => _h ??= await p.openFile('$root/s${20 * mib}'), inner: 6),
  'seq_256k_x20': T((x) async {
    for (var i = 0; i < 20; i++) {
      if ((await p.readFromHandle(_h!, offset: i * 256 * kib, length: 256 * kib)).length != 256 * kib) throw 'short';
    }
  }, pre: (x) async => _h ??= await p.openFile('$root/s${20 * mib}')),
  'readFile_5m': T((x) async {
    if ((await p.readFile('$root/s${5 * mib}')).length != 5 * mib) throw 'short';
  }, inner: 2),
  'range_64k': T((x) => p.readFileRange('$root/s${5 * mib}', offset: mib, length: 64 * kib), inner: 4),
  'stat': T((x) => p.stat('$root/s$mib'), inner: 6),
  'stat_x100': T((x) => Future.wait([for (var i = 0; i < 100; i++) p.stat('$root/tree/f${i % 50}')])),
  'rename': T((x) => p.rename(x, '${x}b'), pre: (x) => dup(x, 10), post: (x) => admin.deleteFile('${x}b'), inner: 3),
  'delete': T((x) => p.deleteFile(x), pre: (x) => dup(x, 10), inner: 3),
  'write_20k': T((x) => p.writeFile(x, Uint8List.sublistView(data, 0, 20 * kib)), post: (x) => admin.deleteFile(x), inner: 3),
  'reconnect_stat': T((x) => p.stat('$root/s$mib'), pre: (x) async {
    for (final w in poolWorkers(p)) {
      await w.failNext(1);
    }
  }, post: (x) => Future<void>.delayed(const Duration(milliseconds: 400))),
  // use: a person's own pauses between them (settle), what follows is one chain
  'open_big_folder': T((x) async {
    await p.listDirectory('$root/big');
    await Future.wait([for (var i = 0; i < 12; i++) p.readFile('$root/album/cover$i.jpg')]);
  }, inner: 3),
  'cover_60k': T((x) => whole('$root/album/cover${seq % 12}.jpg', 60 * kib), inner: 4),
  'read_1m': T((x) => whole('$root/s$mib', mib), inner: 3),
  'photos12_1m': T((x) => Future.wait([for (var i = 0; i < 12; i++) p.readFile('$root/s$mib')]), inner: 4),
  'photos4_1m': T((x) => Future.wait([for (var i = 0; i < 4; i++) p.readFile('$root/s$mib')]), inner: 4),
  'files8_5m': T((x) => Future.wait([for (var i = 0; i < 8; i++) p.readFile('$root/s${5 * mib}')]), inner: 2),
  'read1m_x6': T((x) async { for (var i = 0; i < 6; i++) { await p.readFile('$root/s$mib'); } }, inner: 2),
  'read5m_x4': T((x) async { for (var i = 0; i < 4; i++) { await p.readFile('$root/s${5 * mib}'); } }, inner: 2),
  'range2m_x6': T((x) async { for (var i = 0; i < 6; i++) { await p.readFileRange('$root/s${5 * mib}', offset: mib, length: 2 * mib); } }, inner: 2),
  'range1m_x12': T((x) => Future.wait([for (var i = 0; i < 12; i++) p.readFileRange('$root/s${20 * mib}', offset: i * mib, length: mib)]), inner: 4),
  'handles4_read1m': T((x) => Future.wait([for (var i = 0; i < 4; i++) p.withFile('$root/s${5 * mib}', (h) => h.read(length: mib))]), inner: 4),
  'read_10k': T((x) => whole('$root/s10k', 10 * kib), inner: 3),
  'tags_one': T((x) => p.withFile('$root/s${5 * mib}', (f) => f.read(length: 64 * kib)), inner: 3),
  'index_100': T((x) async {
    final q = [for (var i = 0; i < 100; i++) i].iterator;
    Future<void> lane() async {
      while (q.moveNext()) {
        await p.withFile('$root/tree/f${q.current % 50}', (f) => f.read(length: 4 * kib));
      }
    }

    await Future.wait([for (var l = 0; l < 20; l++) lane()]);
  }),
  'covers_serial4': T((x) async {
    for (var i = 0; i < 4; i++) {
      await p.readFile('$root/album/cover$i.jpg');
    }
  }, inner: 3),
  'video_open': T((x) async {
    await p.stat('$root/s${20 * mib}');
    final (h, size) = await p.openFileWithSize('$root/s${20 * mib}');
    await p.readFromHandle(h, offset: 0, length: 64 * kib);
    await p.readFromHandle(h, offset: size - 64 * kib, length: 64 * kib);
    await p.readFromHandle(h, offset: 64 * kib, length: mib);
    unawaited(p.closeHandle(h));
  }, inner: 3),
  // err: calls that fail
  'err_stat': T((x) => fails(p.stat('$root/none')), inner: 5),
  'err_open': T((x) => fails(p.openFile('$root/none')), inner: 5),
  'err_read': T((x) => fails(p.readFile('$root/none')), inner: 5),
  'err_ls': T((x) => fails(p.listDirectory('$root/none')), inner: 5),
  'err_ls_file': T((x) => fails(p.listDirectory('$root/s$mib')), inner: 5),
  'err_write_nodir': T((x) => fails(p.writeFile('$root/none/x', Uint8List(100))), inner: 5),
  'err_rename_there': T((x) => fails(p.rename('$root/s${16 * kib}', '$root/s${20 * kib}')), inner: 5),
  'err_rmdir_full': T((x) => fails(p.rmdir('$root/tree')), inner: 5),
  // busy: short calls while another one transfers
  'stat_during_sf': during((x) => p.stat('$root/s$mib')),
  'ls_during_sf': during((x) => p.listDirectory('$root/album')),
  // behind a download, and behind a file read one MiB after the other through a handle
  'stat_during_dl': during((x) => p.stat('$root/s$mib'), behind: (k) => p.downloadToFile('$root/s${20 * mib}', '${tmp.path}/d', cancelToken: k)),
  'stat_during_h': during((x) => p.stat('$root/s$mib'), behind: (k) => p.withFile('$root/s${20 * mib}', (h) async {
    for (var at = 0; at < 20 * mib && !k.isCancelled; at += mib) {
      await h.read(offset: at, length: mib);
    }
  })),
  // the same through openFile, and a stream that starts right behind another read
  'stat_during_oh': during((x) => p.stat('$root/s$mib'), behind: (k) async {
    final h = await p.openFile('$root/s${20 * mib}');
    for (var at = 0; at < 20 * mib && !k.isCancelled; at += mib) {
      await p.readFromHandle(h, offset: at, length: mib);
    }
    await p.closeHandle(h);
  }),
  for (final (name, first) in [
    ('stat_sf_after_rf', () => p.readFile('$root/s${5 * mib}').then<void>((_) {})),
    ('stat_sf_after_ls', () => p.listDirectory('$root/big').then<void>((_) {})),
    ('stat_sf_after_sf', () => drain('$root/s$mib', mib)),
  ])
    name: T((x) => p.stat('$root/s$mib'), pre: (x) async {
      await Future<void>.delayed(const Duration(milliseconds: 1000));
      await first();
      final k = _behind = Smb2CancelToken();
      _behindDone = p.streamFile('$root/s${20 * mib}', cancelToken: k).drain<void>().then<void>((_) {}, onError: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }, post: (x) async {
      _behind.cancel();
      await _behindDone;
    }, inner: 4),
  'dl_60k_x4': T((x) async {
    for (var i = 0; i < 4; i++) {
      await p.downloadToFile('$root/album/cover$i.jpg', '${tmp.path}/d');
    }
  }, inner: 3),
  'stat_during_sf_500': during((x) => p.stat('$root/s$mib'), wait: 500),
  'stat_during_sf_1s': during((x) => p.stat('$root/s$mib'), wait: 1000),
  'ls_during_sf_500': during((x) => p.listDirectory('$root/album'), wait: 500),
  'ls_during_sf_1s': during((x) => p.listDirectory('$root/album'), wait: 1000),
  // the first 3 MiB of a stream
  'sf_first_3m': T((x) async {
    var n = 0;
    await for (final c in p.streamFile('$root/s${20 * mib}')) {
      if ((n += c.length) >= 3 * mib) break;
    }
  }),
  'seek_during_sf': during((x) async => p.readFileRange('$root/s${20 * mib}', offset: 9 * mib, length: 64 * kib)),
  // behind a readFile of 20 MiB
  'range_during_rf': during((x) async => p.readFileRange('$root/s${20 * mib}', offset: 9 * mib, length: 256 * kib), file: true),
  'stat_during_rf': during((x) => p.stat('$root/s$mib'), file: true),
  'open_during_rf': during((x) async { final (h, _) = await p.openFileWithSize('$root/s$mib'); await p.readFromHandle(h, length: 64 * kib); await p.closeHandle(h); }, file: true),
  'readFile_20m': T((x) => whole('$root/s${20 * mib}', 20 * mib), inner: 2),
  'range_9m': T((x) async { if ((await p.readFileRange('$root/s${20 * mib}', offset: mib, length: 9 * mib)).length != 9 * mib) throw 'short'; }, inner: 2),
  // The folder the other version made: whether a difference is of the folder or of the version.
  'ls5_other': T((x) async {
    final o = await other; // known since the warm run
    await Future.wait([for (var i = 0; i < 5; i++) p.listDirectory('$o/big')]);
  }, inner: 3),
  'ls5': T((x) => Future.wait([for (var i = 0; i < 5; i++) p.listDirectory('$root/big')]), inner: 3),
  'stat_during_up': during((x) => p.stat('$root/s$mib'), up: true),
  // rest: the buffers were freed
  'paused_sf1m': T((x) => drain('$root/s$mib', mib), pre: (x) async => p.pauseChecks(), post: (x) => p.checkConnections()),
  'paused_sf16k_x10': T((x) async {
    for (var i = 0; i < 10; i++) {
      await drain('$root/s${16 * kib}', 16 * kib);
    }
  }, pre: (x) async => p.pauseChecks(), post: (x) => p.checkConnections()),
  'paused_sw_4m': T((x) => p.streamWrite(x, pieces(4 * mib, 64 * kib)), pre: (x) async => p.pauseChecks(), post: (x) async {
    await p.checkConnections();
    await admin.deleteFile(x);
  }),
  'resumed_sf5m': T((x) => drain('$root/s${5 * mib}', 5 * mib), pre: (x) async {
    p.pauseChecks();
    await p.checkConnections();
  }),
  // idleCheck of 1 s: two checks without a transfer free the buffers
  'idle_sf1m': T((x) => drain('$root/s$mib', mib, _idlePool), pre: (x) async {
    _idlePool ??= await connectIdle(const Duration(seconds: 1));
    await drain('$root/s$mib', mib, _idlePool);
    await Future<void>.delayed(const Duration(milliseconds: 2600));
  }),
};

Future<void> main(List<String> a) async {
  final [host, direct, workers, piped, settleMs, tmpDir] = a;
  settle = Duration(milliseconds: int.parse(settleMs));
  Future<Smb2Pool> connect(String h, int w, bool pip, [Duration idle = const Duration(minutes: 1)]) =>
      (w == 0 ? Smb2Pool.connect(host: h, share: 'public', user: Platform.environment['SMB2_USER'] ?? 'testuser', password: Platform.environment['SMB2_PASS'] ?? 'testpass', idleCheck: idle) : Smb2Pool.connect(host: h, share: 'public', user: Platform.environment['SMB2_USER'] ?? 'testuser', password: Platform.environment['SMB2_PASS'] ?? 'testpass', workers: w, pipelined: pip, idleCheck: idle));
  connectIdle = (idle) => connect(host, int.parse(workers), piped == '1', idle);
  tmp = Directory('$tmpDir/$pid')..createSync(recursive: true);
  admin = await connect(direct, 4, true);
  p = await connect(host, int.parse(workers), piped == '1');
  root = 'perf/$pid';
  await admin.mkdir('$root/tree', recursive: true);
  await admin.mkdir('$root/deep/a/b', recursive: true);
  await dup('$root/s10k', 10 * kib);
  for (final n in [16 * kib, 20 * kib, mib, 5 * mib, 20 * mib]) {
    await dup('$root/s$n', n);
  }
  await admin.mkdir('$root/album');
  await admin.mkdir('$root/big');
  await Future.wait([
    for (var i = 0; i < 50; i++) dup('$root/tree/f$i', 4 * kib),
    for (var i = 0; i < 12; i++) dup('$root/album/cover$i.jpg', 60 * kib),
    for (var i = 0; i < 1000; i++) dup('$root/big/A file of the library number $i.flac', 1),
  ]);
  File('${tmp.path}/s8').writeAsBytesSync(Uint8List.sublistView(data, 0, 8 * mib));
  File('${tmp.path}/s20').writeAsBytesSync(data);
  // The other workers join after connect.
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  stdout.writeln(jsonEncode({'ready': tests.keys.toList()}));
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line == 'quit') break;
    final [name, w] = line.split(' ');
    warm = w == '1';
    final t = tests[name]!;
    final ms = <double>[], cpu = <double>[];
    var peak = 0, grew = 0;
    try {
      for (var i = 0; i < t.inner; i++) {
        final x = fresh('x');
        await t.pre?.call(x);
        resetPeak();
        final before = _status('VmRSS');
        final c = cpuMs();
        final sw = Stopwatch()..start();
        await t.run(x);
        ms.add(sw.elapsedMicroseconds / 1e3);
        // What goes on behind the call, as a close, is CPU of the call too.
        await Future<void>.delayed(settle);
        cpu.add(cpuMs() - c);
        final hwm = _status('VmHWM');
        if (hwm > peak) peak = hwm;
        if (hwm - before > grew) grew = hwm - before;
        await t.post?.call(x);
      }
      stdout.writeln(jsonEncode({'ms': ms, 'cpu': cpu, 'peak_kb': peak, 'grew_kb': grew}));
    } on Object catch (e) {
      stdout.writeln(jsonEncode({'error': '$e'}));
    }
  }
  if (_h != null) await p.closeHandle(_h!);
  await _idlePool?.disconnect();
  await p.disconnect();
  await admin.rmdir(root, recursive: true);
  await admin.disconnect();
  tmp.deleteSync(recursive: true);
  await stdout.flush();
  exit(0);
}
