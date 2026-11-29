// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// A markdown table of base against new from the JSON lines of
/// benchmark/bench.dart, one table per link profile:
///
///     dart run benchmark/summarize.dart results.jsonl [--base base --new new]
///
/// Rounds of the same build, profile and test are folded into the median of
/// their p50 and of their IQR. A difference is marked when it is larger than
/// the larger of the two IQRs.
library;

import 'dart:convert';
import 'dart:io';

double _median(List<double> xs) {
  final s = [...xs]..sort();
  final m = s.length ~/ 2;
  return s.length.isOdd ? s[m] : (s[m - 1] + s[m]) / 2;
}

String _fmt(double? x) => x == null
    ? '-'
    : x >= 100
    ? x.toStringAsFixed(0)
    : x >= 10
    ? x.toStringAsFixed(1)
    : x.toStringAsFixed(2);

/// The rounds of one build of one measurement.
class _Rounds {
  final p50 = <double>[];
  final iqr = <double>[];
  final rt = <double>[];
  String unit = '';
  bool higher = false;

  double get median => _median(p50);
  double get spread => _median(iqr);
  double? get roundTrips => rt.isEmpty ? null : _median(rt);
}

void main(List<String> argv) {
  final files = <String>[];
  var base = 'base';
  var next = 'new';
  for (var i = 0; i < argv.length; i++) {
    switch (argv[i]) {
      case '--base':
        base = argv[++i];
      case '--new':
        next = argv[++i];
      default:
        files.add(argv[i]);
    }
  }
  if (files.isEmpty) {
    stderr.writeln(
      'dart run benchmark/summarize.dart <results.jsonl>... '
      '[--base base] [--new new]',
    );
    exit(64);
  }
  // profile -> configuration and test -> build -> rounds
  final table = <String, Map<String, Map<String, _Rounds>>>{};
  final refs = <String, String>{};
  for (final path in files) {
    for (final line in File(path).readAsLinesSync()) {
      if (!line.startsWith('{')) continue;
      final r = jsonDecode(line) as Map<String, Object?>;
      final build = r['build']! as String;
      if (r['ref'] case final String ref) refs[build] = ref;
      final config = [
        r['mode'],
        'w${r['workers']}',
        if (r['interactive'] != 0) 'i${r['interactive']}',
        if (r['pipelined'] == true) 'pipelined',
      ].join(' ');
      final rounds = table
          .putIfAbsent(r['label']! as String, () => {})
          .putIfAbsent('${r['test']}\t$config', () => {})
          .putIfAbsent(build, _Rounds.new);
      rounds
        ..p50.add((r['p50']! as num).toDouble())
        ..iqr.add((r['iqr']! as num).toDouble())
        ..unit = r['unit']! as String
        ..higher = r['better'] == 'higher';
      if (r['rt_per_call'] case final num rt) rounds.rt.add(rt.toDouble());
    }
  }
  final out = StringBuffer();
  if (refs.isNotEmpty) {
    out.writeln('$base: ${refs[base] ?? '?'}, $next: ${refs[next] ?? '?'}\n');
  }
  for (final MapEntry(key: label, value: rows) in table.entries) {
    out
      ..writeln('### $label\n')
      ..writeln(
        '| test | config | unit | $base p50 | $next p50 | $next/$base '
        '| IQR $base / $next | RT/call $base → $next | beyond IQR |',
      )
      ..writeln('|---|---|---|--:|--:|--:|--:|--:|---|');
    for (final MapEntry(key: key, value: builds) in rows.entries) {
      final [test, config] = key.split('\t');
      final b = builds[base];
      final n = builds[next];
      final any = (b ?? n)!;
      String ratio = '-', beyond = '-';
      if (b != null && n != null && b.median > 0) {
        ratio = (n.median / b.median).toStringAsFixed(2);
        final delta = n.median - b.median;
        final noise = b.spread > n.spread ? b.spread : n.spread;
        if (delta.abs() > noise) {
          final better = any.higher ? delta > 0 : delta < 0;
          beyond = better ? 'yes, faster' : 'yes, slower';
        } else {
          beyond = 'no';
        }
      }
      final rt = b?.roundTrips != null || n?.roundTrips != null
          ? '${_fmt(b?.roundTrips)} → ${_fmt(n?.roundTrips)}'
          : '-';
      out.writeln(
        '| $test | $config | ${any.unit} | ${_fmt(b?.median)} '
        '| ${_fmt(n?.median)} | $ratio '
        '| ${_fmt(b?.spread)} / ${_fmt(n?.spread)} | $rt | $beyond |',
      );
    }
    out.writeln();
  }
  stdout.write(out);
}
