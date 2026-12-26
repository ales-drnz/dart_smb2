// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Latency and throughput of a pool against the Samba of the integration
/// suites, one JSON line per measurement (see benchmark/README.md):
///
///     dart run benchmark/bench.dart --host 127.0.0.1:1445 --label wifi \
///         --rtt-ms 5 --tests small_read,list_small --out results.jsonl
///
/// With --seed the data under `bench/` on the share is written first where
/// it is missing; with --smoke the round trips of a 4 KiB readFile and of a
/// small listing are checked against fixed limits, and the exit code is 1
/// above them. With --local-host the same calls are timed first on the
/// server without the relay, and that local work is taken off the time
/// before it is counted in round trips.
///
/// Only the public API of the package is used, so the same file runs
/// against every release it is compared with; --window alone reaches an
/// internal setting, through mirrors, and fails on a release without it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
// ignore: deprecated_member_use, --window has no other way (see above)
import 'dart:mirrors';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';

const _mib = 1024 * 1024;

/// The tests run when --tests is not given.
const _defaultTests = [
  'list_small',
  'list_flat',
  'tree',
  'small_read',
  'open_read',
  'with_file',
  'range_read',
  'seq_read',
  'stream_vs_stat',
];

/// Every test, which `--tests all` runs.
const _allTests = [
  ..._defaultTests,
  'stream_start',
  'play_vs_stat',
  'paced_stream',
  'upload_vs_stat',
  'upload',
  'download',
  'copy',
  'copy_tree',
  'upload_small',
  'rmdir_tree',
  'cold',
];

/// The round trips per call the smoke check allows, by test.
const _smokeLimits = {'small_read': 1.5, 'list_small': 1.5};

/// The layout of the seed, under `bench/` on the share.
const _flatCount = 10000;
const _treeDirs = 100;
const _treeFiles = 100;
const _smallCount = 2000;
const _smallSize = 4096;
const _bigMinMib = 256;

String _flat(int i) => 'bench/flat/file_${i.toString().padLeft(5, '0')}.dat';
String _treeDir(int d) => 'bench/tree/dir_${d.toString().padLeft(3, '0')}';
String _track(int i) => 'track_${i.toString().padLeft(3, '0')}.flac';
String _small(int i) => 'bench/small/s_${i.toString().padLeft(4, '0')}.bin';
const _big = 'bench/big.bin';
const _probeDir = 'bench/tree/dir_000';

/// The CPU time this process has used, every thread of it, or null where
/// /proc does not tell. Its ticks are of 10 ms.
double? _cpuMs() {
  final stat = File('/proc/self/stat');
  if (!stat.existsSync()) return null;
  // The name of the program, in brackets, may have spaces.
  final fields = stat.readAsStringSync().split(') ').last.split(' ');
  return (int.parse(fields[11]) + int.parse(fields[12])) * 10;
}

final _usage =
    '''
dart run benchmark/bench.dart [options]

  --host H[:P]      server (127.0.0.1)
  --share S         share (public); --user, --password (testuser, testpass)
  --workers N       pool workers (1); --interactive N (0)
  --pipelined       pipelined workers (releases that have them)
  --window W        read window of the pipelined workers: fixed (1 MiB, as
                    before 0.7.0) or adaptive (sized to the link); the
                    build's own without it
  --mode M          plain | sign | seal (plain)
  --tests A,B       tests, or `all` (${_defaultTests.join(',')})
  --reps N          repetitions (10); per-call tests make --calls calls each
  --calls N         calls per repetition of the per-call tests (20)
  --big-mib N       MiB streamed or transferred (64)
  --label L         name of the link profile (loopback)
  --build B         name of the build, base or new (local)
  --ref R           the git ref or commit of the build, recorded as is
  --rtt-ms X        round trip of the profile: adds round trips per call
  --local-host H    the same server without the relay: each test runs there
                    first, and its p50 is taken off before the round trips
  --out FILE        append the JSON lines to FILE instead of stdout
  --seed            write the missing seed data first
  --seed-only       write the missing seed data, measure nothing
  --smoke           small_read and list_small, checked against limits''';

late final Map<String, String> _args;
String _arg(String name, String fallback) => _args[name] ?? fallback;
int _int(String name, int fallback) => int.parse(_arg(name, '$fallback'));
bool _flag(String name) => _args[name] == 'true';
IOSink? _sink;
final _records = <Map<String, Object?>>[];

/// The p50 of each test on --local-host, and whether it is being measured.
final _localP50 = <String, double>{};
var _measuringLocal = false;

Map<String, String> _parse(List<String> argv) {
  const flags = {'pipelined', 'seed', 'seed-only', 'smoke', 'help'};
  final out = <String, String>{};
  for (var i = 0; i < argv.length; i++) {
    final a = argv[i];
    if (!a.startsWith('--')) throw FormatException('Unexpected argument $a');
    final name = a.substring(2);
    final eq = name.indexOf('=');
    if (eq >= 0) {
      out[name.substring(0, eq)] = name.substring(eq + 1);
    } else if (flags.contains(name)) {
      out[name] = 'true';
    } else if (i + 1 < argv.length) {
      out[name] = argv[++i];
    } else {
      throw FormatException('$a needs a value');
    }
  }
  return out;
}

/// The machine the numbers come from.
Map<String, Object?> _environment() {
  double? load;
  if (Platform.isLinux) {
    try {
      load = double.parse(
        File('/proc/loadavg').readAsStringSync().split(' ').first,
      );
    } on Object {
      load = null;
    }
  }
  return {
    'dart': Platform.version.split(' ').first,
    'os': Platform.operatingSystem,
    'os_version': Platform.operatingSystemVersion,
    'cpus': Platform.numberOfProcessors,
    'loadavg1': ?load,
  };
}

/// The value at [p] (0 to 1) of the sorted [s], interpolated.
double _pct(List<double> s, double p) {
  final x = (s.length - 1) * p;
  final lo = x.floor();
  final hi = x.ceil();
  return s[lo] + (s[hi] - s[lo]) * (x - lo);
}

double _round(double x) => double.parse(x.toStringAsFixed(3));

/// One measurement: [samples] in [unit], where [higherIsBetter] says which
/// way is faster. A latency in ms over a profile with a known round trip
/// also gets its round trips.
void _emit(
  String test,
  List<double> samples,
  String unit, {
  bool higherIsBetter = false,
  Map<String, Object?> extra = const {},
}) {
  if (samples.isEmpty) return;
  final s = [...samples]..sort();
  final p25 = _pct(s, 0.25);
  final p75 = _pct(s, 0.75);
  final p50 = _pct(s, 0.5);
  if (_measuringLocal) {
    _localP50[test] = p50;
    return;
  }
  final rtt = double.tryParse(_arg('rtt-ms', ''));
  final local = _localP50[test];
  final record = <String, Object?>{
    'schema': 1,
    'build': _arg('build', 'local'),
    'ref': ?_args['ref'],
    'label': _arg('label', 'loopback'),
    'mode': _arg('mode', 'plain'),
    'workers': _int('workers', 1),
    'interactive': _int('interactive', 0),
    'pipelined': _flag('pipelined'),
    'window': ?_args['window'],
    'test': test,
    'unit': unit,
    'better': higherIsBetter ? 'higher' : 'lower',
    'n': s.length,
    'p50': _round(p50),
    'p95': _round(_pct(s, 0.95)),
    'p25': _round(p25),
    'p75': _round(p75),
    'iqr': _round(p75 - p25),
    'min': _round(s.first),
    'max': _round(s.last),
    ...extra,
    if (rtt != null && rtt > 0) 'rtt_ms': rtt,
    if (rtt != null && rtt > 0 && unit.startsWith('ms'))
      'rt_per_call': _round(p50 / rtt),
    if (local != null) 'local_p50': _round(local),
    if (rtt != null && rtt > 0 && local != null && unit.startsWith('ms'))
      'rt_net': _round((p50 - local) / rtt),
    'env': _environment(),
    'time': DateTime.now().toUtc().toIso8601String(),
  };
  _records.add(record);
  final line = jsonEncode(record);
  if (_sink case final sink?) {
    sink.writeln(line);
  } else {
    stdout.writeln(line);
  }
  final rt = record['rt_net'] ?? record['rt_per_call'];
  stderr.writeln(
    '${_arg('build', 'local')} ${_arg('label', 'loopback')} '
    '${test.padRight(22)} p50 ${p50.toStringAsFixed(2)} $unit '
    'IQR ${(p75 - p25).toStringAsFixed(2)} n ${s.length}'
    '${rt == null ? '' : '  $rt RT'}',
  );
}

double _ms(Stopwatch sw) => sw.elapsedMicroseconds / 1e3;

/// [call] once untimed, then [count] timed calls: their times in ms.
Future<List<double>> _timeCalls(
  int count,
  Future<void> Function(int i) call,
) async {
  await call(0);
  final ms = <double>[];
  for (var i = 0; i < count; i++) {
    final sw = Stopwatch()..start();
    await call(i);
    ms.add(_ms(sw));
  }
  return ms;
}

/// Streams [mib] MiB of the big file: the MiB/s.
Future<double> _stream(Smb2Pool pool, int mib, {double? pace}) async {
  final sw = Stopwatch()..start();
  var n = 0;
  // Up to its end: a stream left in the middle has its next chunk on the way,
  // which the next measure would wait behind.
  await for (final chunk in pool.streamFile(_big, end: mib * _mib)) {
    n += chunk.length;
    if (pace != null) {
      final due = Duration(microseconds: (n / _mib / pace * 1e6).round());
      final wait = due - sw.elapsed;
      if (wait > Duration.zero) await Future<void>.delayed(wait);
    }
  }
  return n / _mib / (sw.elapsedMicroseconds / 1e6);
}

/// A stat and a small listing every 20 ms while [running] holds: their
/// latencies in ms.
Future<(List<double>, List<double>)> _probe(
  Smb2Pool pool,
  bool Function() running,
) async {
  final stat = <double>[];
  final list = <double>[];
  while (running()) {
    final a = Stopwatch()..start();
    await pool.stat(_big);
    stat.add(_ms(a));
    final b = Stopwatch()..start();
    await pool.listDirectory(_probeDir);
    list.add(_ms(b));
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return (stat, list);
}

/// Runs [action] over [items], [width] at a time.
Future<void> _each<T>(
  Iterable<T> items,
  int width,
  Future<void> Function(T) action,
) async {
  final it = items.iterator;
  Future<void> lane() async {
    while (it.moveNext()) {
      await action(it.current);
    }
  }

  await Future.wait([for (var i = 0; i < width; i++) lane()]);
}

/// Writes what is missing of the seed: names already there are kept.
Future<void> _seed(Smb2Pool pool) async {
  Future<Set<String>> names(String dir) async {
    if (!await pool.exists(dir)) {
      await pool.mkdir(dir, recursive: true);
      return {};
    }
    return {for (final e in await pool.listDirectory(dir)) e.name};
  }

  final empty = Uint8List(0);
  final have = await names('bench/flat');
  await _each(
    [
      for (var i = 0; i < _flatCount; i++)
        if (!have.contains(_flat(i).split('/').last)) _flat(i),
    ],
    8,
    (p) => pool.writeFile(p, empty),
  );
  for (var d = 0; d < _treeDirs; d++) {
    final dir = _treeDir(d);
    final have = await names(dir);
    await _each(
      [
        for (var i = 0; i < _treeFiles; i++)
          if (!have.contains(_track(i))) '$dir/${_track(i)}',
      ],
      8,
      (p) => pool.writeFile(p, empty),
    );
  }
  final rnd = Random(1);
  Uint8List noise(int n) {
    final b = Uint8List(n);
    for (var i = 0; i < n; i++) {
      b[i] = rnd.nextInt(256);
    }
    return b;
  }

  final small = noise(_smallSize);
  final haveSmall = await names('bench/small');
  await _each(
    [
      for (var i = 0; i < _smallCount; i++)
        if (!haveSmall.contains(_small(i).split('/').last)) _small(i),
    ],
    8,
    (p) => pool.writeFile(p, small),
  );
  await names('bench/out');
  final need = max(_bigMinMib, _int('big-mib', 64)) * _mib;
  if (!await pool.exists(_big) || await pool.fileSize(_big) < need) {
    stderr.writeln('Seeding $_big (${need ~/ _mib} MiB)');
    await pool.writeFile(_big, noise(need));
  }
}

/// Sets the read window of the pipelined workers spawned from now on:
/// `fixed` at 1 MiB with sub-reads of 512 KiB, the values of the releases
/// before 0.7.0, or `adaptive`. The setting is internal
/// (`Worker.debugReadWindow`), and missing from older releases, so it is
/// reached through mirrors, for this file to compile against them all.
void _setWindow(String mode) {
  final Object? value = switch (mode) {
    'fixed' => _mib,
    'adaptive' => null,
    _ => throw FormatException('fixed or adaptive, not $mode'),
  };
  final library = currentMirrorSystem()
      .libraries[Uri.parse('package:dart_smb2/src/pool/worker.dart')];
  final worker = library?.declarations[#Worker];
  if (worker is! ClassMirror ||
      worker.declarations[#debugReadWindow] is! VariableMirror) {
    throw UnsupportedError('this build has no setting of the read window');
  }
  worker.setField(#debugReadWindow, value);
}

Future<Smb2Pool> _connect(String host) {
  final mode = _arg('mode', 'plain');
  if (!const {'plain', 'sign', 'seal'}.contains(mode)) {
    throw FormatException('--mode is plain, sign or seal, not $mode');
  }
  final named = <Symbol, Object?>{
    #host: host,
    #share: _arg('share', 'public'),
    #user: _arg('user', 'testuser'),
    #password: _arg('password', 'testpass'),
    #workers: _int('workers', 1),
    #interactiveWorkers: _int('interactive', 0),
    #signing: mode == 'sign',
    #seal: mode == 'seal',
    #version: _arg('version', 'any') == '3.0.2'
        ? Smb2Version.v302
        : Smb2Version.any,
    #timeout: const Duration(seconds: 120),
    // Not in every release: passed only when asked for, so the file still
    // compiles against those without it.
    if (_flag('pipelined')) #pipelined: true,
  };
  return Function.apply(Smb2Pool.connect, const [], named) as Future<Smb2Pool>;
}

Future<void> main(List<String> argv) async {
  try {
    _args = _parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$_usage');
    exit(64);
  }
  if (_flag('help')) {
    stdout.writeln(_usage);
    return;
  }
  final smoke = _flag('smoke');
  final reps = _int('reps', 10);
  final calls = _int('calls', 20);
  final bigMib = _int('big-mib', 64);
  final requested = smoke
      ? _smokeLimits.keys.toList()
      : _arg('tests', _defaultTests.join(',')).split(',');
  final tests = requested.contains('all') ? _allTests : requested;
  for (final t in tests) {
    if (!_allTests.contains(t)) {
      stderr.writeln('Unknown test $t\n\n$_usage');
      exit(64);
    }
  }
  if (_args['window'] case final w?) {
    try {
      _setWindow(w);
    } on Object catch (e) {
      stderr.writeln('--window $w: $e');
      exit(64);
    }
  }
  if (smoke && double.tryParse(_arg('rtt-ms', '')) == null) {
    stderr.writeln('--smoke needs --rtt-ms');
    exit(64);
  }
  if (_args['out'] case final out?) {
    _sink = File(out).openWrite(mode: FileMode.append);
  }
  final pool = await _connect(_arg('host', '127.0.0.1'));
  final localPool = switch (_args['local-host']) {
    final h? => await _connect(h),
    null => null,
  };
  // The workers after the first join while nobody waits for them: their
  // logins would count in the first measurement.
  await Future<void>.delayed(const Duration(seconds: 3));
  final scratch =
      'bench/out/run_${pid}_${DateTime.now().millisecondsSinceEpoch}';
  final local = await Directory.systemTemp.createTemp('dart_smb2_bench');
  try {
    if (_flag('seed') || _flag('seed-only')) await _seed(pool);
    if (_flag('seed-only')) return;
    for (final test in tests) {
      if (localPool != null) {
        _measuringLocal = true;
        await _run(
          localPool,
          test,
          reps: reps,
          calls: calls,
          bigMib: bigMib,
          scratch: scratch,
          local: local,
        );
        _measuringLocal = false;
      }
      await _run(
        pool,
        test,
        reps: reps,
        calls: calls,
        bigMib: bigMib,
        scratch: scratch,
        local: local,
      );
    }
  } finally {
    if (await pool.exists(scratch)) {
      await pool.rmdir(scratch, recursive: true);
    }
    await pool.disconnect();
    await localPool?.disconnect();
    await local.delete(recursive: true);
    await _sink?.close();
  }
  if (smoke) exitCode = _checkSmoke();
}

/// 0 when every smoke measurement is within its limit, 1 otherwise.
int _checkSmoke() {
  var failed = false;
  for (final r in _records) {
    final limit = _smokeLimits[r['test']];
    final rt = (r['rt_net'] ?? r['rt_per_call']) as double?;
    if (limit == null || rt == null) continue;
    final ok = rt <= limit;
    failed |= !ok;
    stdout.writeln(
      '${ok ? 'ok  ' : 'FAIL'} ${r['test']}: $rt round trips per call '
      '(limit $limit)',
    );
  }
  return failed ? 1 : 0;
}

/// What an app asks as it opens, each on a pool of its own, in ms from
/// before the connect to the last answer.
final _coldCalls = <String, Future<void> Function(Smb2Pool pool)>{
  'connect': (_) async {},
  'stat': (pool) => pool.stat(_small(0)),
  'stats': (pool) =>
      Future.wait([for (var i = 0; i < 8; i++) pool.stat(_small(i))]),
  'screen': (pool) async {
    await pool.listDirectory(_probeDir);
    await Future.wait([for (var i = 0; i < 12; i++) pool.readFile(_small(i))]);
  },
  'reads': (pool) =>
      Future.wait([for (var i = 0; i < 40; i++) pool.readFile(_small(i))]),
  'tree': (pool) =>
      pool.streamDirectory('bench/tree', recursive: true).drain<void>(),
  'stream': (pool) => pool.streamFile(_big).first,
};

Future<double> _cold(Future<void> Function(Smb2Pool pool) calls) async {
  final sw = Stopwatch()..start();
  final pool = await _connect(
    _measuringLocal ? _args['local-host']! : _arg('host', '127.0.0.1'),
  );
  await calls(pool);
  final ms = sw.elapsedMicroseconds / 1000;
  // The logins still under way are not of the next measurement.
  await Future<void>.delayed(const Duration(milliseconds: 500));
  await pool.disconnect();
  return ms;
}

Future<void> _run(
  Smb2Pool pool,
  String test, {
  required int reps,
  required int calls,
  required int bigMib,
  required String scratch,
  required Directory local,
}) async {
  final perCall = reps * calls;
  switch (test) {
    case 'list_small':
      _emit(
        test,
        await _timeCalls(perCall, (_) => pool.listDirectory(_probeDir)),
        'ms',
        extra: {'entries': _treeFiles},
      );
    case 'list_flat':
      _emit(
        test,
        await _timeCalls(reps, (_) => pool.listDirectory('bench/flat')),
        'ms',
        extra: {'entries': _flatCount},
      );
    case 'tree':
      _emit(
        test,
        await _timeCalls(
          reps,
          (_) =>
              pool.streamDirectory('bench/tree', recursive: true).drain<void>(),
        ),
        'ms',
        extra: {'entries': _treeDirs * (_treeFiles + 1)},
      );
    case 'small_read':
      // One readFile after the other: the round trips of one.
      _emit(
        test,
        await _timeCalls(
          perCall,
          (i) => pool.readFile(_small(i % _smallCount)),
        ),
        'ms',
        extra: {'bytes': _smallSize},
      );
    case 'open_read':
      // Open with the size, one read of the whole file, close.
      _emit(
        test,
        await _timeCalls(perCall, (i) async {
          final (h, size) = await pool.openFileWithSize(
            _small(i % _smallCount),
          );
          await pool.readFromHandle(h, length: size);
          await pool.closeHandle(h);
        }),
        'ms',
        extra: {'bytes': _smallSize},
      );
    case 'with_file':
      // A header and the last 128 bytes, as a reader of tags does.
      _emit(
        test,
        await _timeCalls(
          perCall,
          (i) => pool.withFile(_small(i % _smallCount), (file) async {
            await file.read(length: 1024);
            await file.read(offset: file.size - 128, length: 128);
          }),
        ),
        'ms',
        extra: {'bytes': _smallSize},
      );
    case 'stream_start':
      // The first chunk alone: leaving the stream is not in the time.
      final times = <double>[];
      for (var i = 0; i < perCall; i++) {
        final it = StreamIterator(pool.streamFile(_big));
        final sw = Stopwatch()..start();
        await it.moveNext();
        times.add(_ms(sw));
        await it.cancel();
        await pool.stat(_big);
      }
      _emit(test, times, 'ms');
    case 'range_read':
      // A range that runs past the end of a 4 KiB file.
      _emit(
        test,
        await _timeCalls(
          perCall,
          (i) =>
              pool.readFileRange(_small(i % _smallCount), length: 256 * 1024),
        ),
        'ms',
        extra: {'bytes': _smallSize},
      );
    case 'cold':
      for (final MapEntry(:key, :value) in _coldCalls.entries) {
        await _cold(value);
        _emit('$test:$key', [
          for (var r = 0; r < reps; r++) await _cold(value),
        ], 'ms');
      }
    case 'seq_read':
      await _stream(pool, min(bigMib, 8));
      final speeds = <double>[];
      final cpu = <double>[];
      for (var r = 0; r < reps; r++) {
        final before = _cpuMs();
        speeds.add(await _stream(pool, bigMib));
        if (before != null) cpu.add((_cpuMs()! - before) / bigMib);
      }
      _emit(
        test,
        speeds,
        'MiB/s',
        higherIsBetter: true,
        extra: {'mib': bigMib},
      );
      if (cpu.isNotEmpty) {
        _emit('$test:cpu', cpu, 'ms/MiB', extra: {'mib': bigMib});
      }
    case 'stream_vs_stat':
      // A stream at full speed while the app stats and lists every 20 ms.
      final rates = <double>[];
      final stat = <double>[];
      final list = <double>[];
      for (var r = 0; r < max(1, reps ~/ 5); r++) {
        var on = true;
        final probe = _probe(pool, () => on);
        rates.add(await _stream(pool, bigMib));
        on = false;
        final (s, l) = await probe;
        stat.addAll(s);
        list.addAll(l);
      }
      _emit('$test:stat', stat, 'ms');
      _emit('$test:list', list, 'ms');
      _emit('$test:stream', rates, 'MiB/s', higherIsBetter: true);
    case 'paced_stream':
      // 8 MiB/s taken by the listener, the stat and listing every 20 ms.
      final stat = <double>[];
      final list = <double>[];
      for (var r = 0; r < max(1, reps ~/ 5); r++) {
        var on = true;
        final probe = _probe(pool, () => on);
        await _stream(pool, min(bigMib, 32), pace: 8);
        on = false;
        final (s, l) = await probe;
        stat.addAll(s);
        list.addAll(l);
      }
      _emit('$test:stat', stat, 'ms', extra: {'pace_mib_s': 8});
      _emit('$test:list', list, 'ms', extra: {'pace_mib_s': 8});
    case 'play_vs_stat':
      // A player: 1 MiB every 250 ms through one handle, well under the
      // link, while the app stats and lists every 20 ms.
      var on = true;
      final probe = _probe(pool, () => on);
      final (h, size) = await pool.openFileWithSize(_big);
      for (var i = 0; i < 16 && (i + 1) * _mib <= size; i++) {
        final tick = Future<void>.delayed(const Duration(milliseconds: 250));
        await pool.readFromHandle(h, offset: i * _mib, length: _mib);
        await tick;
      }
      await pool.closeHandle(h);
      on = false;
      final (stat, list) = await probe;
      _emit('$test:stat', stat, 'ms');
      _emit('$test:list', list, 'ms');
    case 'upload_vs_stat':
      // An upload at full speed while the app stats and lists every 20 ms.
      final data = Uint8List(4 * _mib)..fillRange(0, 4 * _mib, 0x5a);
      await pool.mkdir(scratch, recursive: true);
      final rates = <double>[];
      final stat = <double>[];
      final list = <double>[];
      Future<double> send(int mib) async {
        final chunks = (mib / 4).ceil();
        final sw = Stopwatch()..start();
        await pool.streamWrite(
          '$scratch/up_stat.bin',
          Stream.fromIterable([for (var i = 0; i < chunks; i++) data]),
        );
        return chunks * 4 / (sw.elapsedMicroseconds / 1e6);
      }

      await send(min(bigMib, 8));
      for (var r = 0; r < max(1, reps ~/ 5); r++) {
        var on = true;
        final probe = _probe(pool, () => on);
        rates.add(await send(bigMib));
        on = false;
        final (s, l) = await probe;
        stat.addAll(s);
        list.addAll(l);
      }
      _emit('$test:stat', stat, 'ms');
      _emit('$test:list', list, 'ms');
      _emit('$test:upload', rates, 'MiB/s', higherIsBetter: true);
    case 'upload' || 'download' || 'copy':
      final bytes = bigMib * _mib;
      final src = File('${local.path}/big.bin');
      if (!src.existsSync()) {
        src.writeAsBytesSync(Uint8List(bytes)..fillRange(0, bytes, 0x5a));
      }
      await pool.mkdir(scratch, recursive: true);
      if (!await pool.exists('$scratch/big.bin')) {
        await pool.uploadFile(src.path, '$scratch/big.bin');
      }
      Future<void> once() => switch (test) {
        'upload' => pool.uploadFile(src.path, '$scratch/up.bin'),
        'download' => pool.downloadToFile(
          '$scratch/big.bin',
          '${local.path}/down.bin',
        ),
        _ => pool.copy(
          '$scratch/big.bin',
          '$scratch/copy.bin',
          overwrite: true,
        ),
      };
      final ms = await _timeCalls(reps, (_) => once());
      _emit(
        test,
        [for (final t in ms) bigMib / (t / 1000)],
        'MiB/s',
        higherIsBetter: true,
        extra: {'mib': bigMib},
      );
    case 'copy_tree':
      // 20 directories of 10 files of 16 KiB.
      final data = Uint8List(16 * 1024);
      for (var d = 0; d < 20; d++) {
        await pool.mkdir('$scratch/tree/d$d', recursive: true);
        await Future.wait([
          for (var f = 0; f < 10; f++)
            pool.writeFile('$scratch/tree/d$d/f$f.bin', data),
        ]);
      }
      // A new destination each time, so no removal is timed.
      var copies = 0;
      final ms = await _timeCalls(
        reps,
        (_) => pool.copyTree('$scratch/tree', '$scratch/copy_${copies++}'),
      );
      _emit(test, ms, 'ms', extra: {'files': 200, 'bytes_each': 16 * 1024});
    case 'upload_small':
      // 60 files of 20 KiB, all at once, to names that are free.
      final file = File('${local.path}/small')
        ..writeAsBytesSync(Uint8List(20 * 1024));
      await pool.mkdir('$scratch/up', recursive: true);
      var round = 0;
      final ms = await _timeCalls(reps, (_) {
        final n = round++;
        return Future.wait([
          for (var i = 0; i < 60; i++)
            pool.uploadFile(file.path, '$scratch/up/${n}_$i.bin'),
        ]);
      });
      _emit(test, ms, 'ms', extra: {'files': 60, 'bytes_each': 20 * 1024});
    case 'rmdir_tree':
      // 20 directories of 10 empty files; the trees are made beforehand,
      // one for the untimed call too.
      for (var n = 0; n <= reps; n++) {
        for (var d = 0; d < 20; d++) {
          await pool.mkdir('$scratch/rm_$n/d$d', recursive: true);
          await Future.wait([
            for (var f = 0; f < 10; f++)
              pool.writeFile('$scratch/rm_$n/d$d/f$f', Uint8List(0)),
          ]);
        }
      }
      var removed = 0;
      final ms = await _timeCalls(
        reps,
        (_) => pool.rmdir('$scratch/rm_${removed++}', recursive: true),
      );
      _emit(test, ms, 'ms', extra: {'files': 200, 'dirs': 21});
  }
}
