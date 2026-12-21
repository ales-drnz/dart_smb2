// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The read window of a pipelined worker, sized to the link: driven here
/// through a simulated link and a fake clock, so every step is exact.
library;

import 'dart:collection';
import 'dart:math';

// ignore: implementation_imports, the window is package-internal
import 'package:dart_smb2/src/pool/protocol.dart';
// ignore: implementation_imports, the window is package-internal
import 'package:dart_smb2/src/pool/window.dart';
import 'package:test/test.dart';

const _kib = 1024;
const _mib = 1024 * 1024;

/// A link of [bytesPerSecond] downstream with a round trip of [rttMicros],
/// and a server that answers at once: the replies come back one after the
/// other, at the rate of the link.
final class Link {
  double bytesPerSecond;
  int rttMicros;

  /// When the link has sent the replies queued so far.
  int _free = 0;

  Link(this.bytesPerSecond, this.rttMicros);

  /// When a request of [n] bytes sent at [t] is back.
  int land(int t, int n) {
    final arrive = t + rttMicros ~/ 2;
    final start = max(arrive, _free);
    _free = start + (n * 1e6 / bytesPerSecond).round();
    return _free + rttMicros - rttMicros ~/ 2;
  }
}

/// The window, its fake clock and a [Link], with the pipelined worker's
/// rules for sending: sub-reads in order, while the window has room, and
/// always one when nothing is in flight.
final class Bench {
  final Link link;
  late final ReadWindow w;
  int now = 0;

  /// The windows after each landing, in order.
  final List<int> windows = [];

  final Queue<(int, ReadSample, int)> _flying = Queue();
  int _inFlight = 0;

  Bench(this.link, {Duration timeout = const Duration(seconds: 30)}) {
    w = ReadWindow(timeout: timeout, clock: () => now);
  }

  void _at(int t) => now = t;

  /// An echo, as the worker sends before the first read.
  void echo() {
    final at = now;
    _at(link.land(now, 0));
    w.latency(at);
  }

  /// A read of [bytes], split and sent as the worker does, waited for.
  void read(int bytes) {
    w.reading();
    if (w.wantsRtt) echo();
    var left = bytes;
    void refill() {
      var full = false;
      while (left > 0) {
        final n = min(w.subRead, left);
        if (_inFlight > 0 && _inFlight + n > w.window) {
          full = true;
          break;
        }
        final s = w.sent(n, alone: _inFlight == 0);
        _flying.add((link.land(now, n), s, n));
        _inFlight += n;
        left -= n;
      }
      w.passEnded(full: full);
    }

    refill();
    while (_flying.isNotEmpty) {
      final (t, s, n) = _flying.removeFirst();
      _at(t);
      _inFlight -= n;
      w.landed(s, n);
      windows.add(w.window);
      refill();
    }
  }

  /// A stream of [bytes]: one read, so the window, not the reader, is the
  /// limit.
  void stream(int bytes) => read(bytes);

  /// Waits [micros].
  void idle(int micros) => _at(now + micros);
}

void main() {
  test('starts at 1 MiB and 512 KiB, as the fixed window did', () {
    final b = Bench(Link(12.5e6, 20000));
    expect(b.w.window, pipelineReadWindow);
    expect(b.w.subRead, pipelineSubRead);
  });

  test('12.5 MB/s and 20 ms: a window of 400 to 700 KiB, sub-reads of '
      '128 KiB', () {
    final b = Bench(Link(12.5e6, 20000))..stream(64 * _mib);
    expect(b.w.window, inInclusiveRange(400 * _kib, 700 * _kib));
    expect(b.w.subRead, 128 * _kib);
  });

  test('keeps the link full while it shrinks', () {
    final link = Link(12.5e6, 20000);
    final b = Bench(link)..stream(16 * _mib);
    final start = b.now;
    b.stream(32 * _mib);
    final rate = 32 * _mib / ((b.now - start) / 1e6);
    expect(rate, greaterThan(0.95 * link.bytesPerSecond));
  });

  test('grows while the window is the limit', () {
    // 125 MB/s and 20 ms: 2.5 MB in flight to fill it, past 1 MiB.
    final link = Link(125e6, 20000);
    final b = Bench(link)..stream(256 * _mib);
    expect(b.w.window, greaterThan(2500000 + 128 * _kib));
    final start = b.now;
    b.stream(128 * _mib);
    final rate = 128 * _mib / ((b.now - start) / 1e6);
    expect(rate, greaterThan(0.9 * link.bytesPerSecond));
  });

  test('a fast link keeps 0.4 ms of it in flight', () {
    // 2 GB/s and 0.1 ms, a loopback: 1.5 × bandwidth × round trip and a
    // sub-read would be 420 KiB, which the hiccups of a real worker and
    // server leave idle; 0.4 ms of it is 800 KB.
    final b = Bench(Link(2e9, 100))..stream(256 * _mib);
    expect(b.w.window, inInclusiveRange(760000, 840000));
    expect(b.w.window, lessThan(pipelineReadWindow));
    expect(b.w.subRead, 128 * _kib);
  });

  test('stays under its ceiling', () {
    // 1.25 GB/s and 100 ms: 125 MB in flight would fill it.
    final b = Bench(Link(1.25e9, 100000))..stream(2048 * _mib);
    expect(b.windows.reduce(max), lessThanOrEqualTo(pipelineMaxWindow));
    expect(b.w.window, pipelineMaxWindow);
  });

  test('a slow reader does not lower it', () {
    final b = Bench(Link(12.5e6, 20000))..stream(64 * _mib);
    final before = b.w.window;
    // A player that takes 64 KiB every 250 ms, for 5 s: each read is
    // limited by the player, not by the link.
    for (var i = 0; i < 20; i++) {
      b
        ..read(64 * _kib)
        ..idle(250000);
    }
    expect(b.w.window, greaterThanOrEqualTo(before * 0.9));
  });

  test('drops at most by half at a time', () {
    final link = Link(125e6, 20000);
    final b = Bench(link)..stream(256 * _mib);
    link
      ..bytesPerSecond = 2.5e6
      ..rttMicros = 10000;
    b.stream(32 * _mib);
    for (var i = 1; i < b.windows.length; i++) {
      expect(b.windows[i], greaterThanOrEqualTo(b.windows[i - 1] ~/ 2));
    }
    // And it gets there: 2.5 MB/s and 10 ms is 25 KB in flight.
    expect(b.w.window, lessThanOrEqualTo(pipelineMinWindow));
  });

  test('a slow link gets a small window, below 256 KiB', () {
    // 100 KB/s: a second of it is less than the usual floor.
    final b = Bench(Link(100e3, 10000))..stream(4 * _mib);
    expect(b.w.window, lessThan(pipelineMinWindow));
    expect(b.w.window, greaterThanOrEqualTo(pipelineWindowFloor));
  });

  test('keeps the window within a quarter of the timeout', () {
    // 1 MB/s and a 1 s round trip, with a 4 s timeout: the last request of
    // a window waits window / 1 MB/s, which must stay well under 4 s.
    const timeout = Duration(seconds: 4);
    final capped = Bench(Link(1e6, 1000000), timeout: timeout)
      ..stream(32 * _mib);
    expect(capped.w.window, lessThanOrEqualTo(1000000));
    final free = Bench(Link(1e6, 1000000), timeout: Duration.zero)
      ..stream(32 * _mib);
    expect(free.w.window, greaterThan(1000000));
  });

  test('waits for four samples and a round trip', () {
    final b = Bench(Link(12.5e6, 20000));
    // Three sub-reads, no echo: the values it starts with.
    b.w.reading();
    for (var i = 0; i < 3; i++) {
      final s = b.w.sent(pipelineSubRead, alone: true);
      b.idle(60000);
      b.w
        ..passEnded(full: false)
        ..landed(s, pipelineSubRead);
    }
    expect(b.w.window, pipelineReadWindow);
    // A round trip is not enough either.
    b.echo();
    expect(b.w.window, pipelineReadWindow);
    // The fourth sample is.
    final s = b.w.sent(pipelineSubRead, alone: true);
    b.idle(60000);
    b.w
      ..passEnded(full: false)
      ..landed(s, pipelineSubRead);
    expect(b.w.window, lessThan(pipelineReadWindow));
  });

  test('without a round trip it asks for one, once', () {
    final b = Bench(Link(12.5e6, 20000));
    b.w.reading();
    expect(b.w.wantsRtt, isTrue);
    b.echo();
    expect(b.w.wantsRtt, isFalse);
  });

  test('after 10 s idle it starts again from 1 MiB', () {
    final b = Bench(Link(12.5e6, 20000))..stream(64 * _mib);
    expect(b.w.window, lessThan(pipelineReadWindow));
    b
      ..idle(9 * 1000000)
      ..read(64 * _kib);
    expect(b.w.window, lessThan(pipelineReadWindow));
    b
      ..idle(11 * 1000000)
      ..w.reading();
    expect(b.w.window, pipelineReadWindow);
    expect(b.w.subRead, pipelineSubRead);
    // A round trip seen more than 10 s ago is measured again.
    expect(b.w.wantsRtt, isTrue);
  });

  test("the server's MaxReadSize caps the sub-reads", () {
    final w = ReadWindow.fixed(_mib, 512 * _kib, maxReadSize: 64 * _kib);
    expect(w.subRead, 64 * _kib);
    final a = ReadWindow(maxReadSize: 256 * _kib);
    expect(a.subRead, 256 * _kib);
  });

  test('a fixed window does not move', () {
    var t = 0;
    final w = ReadWindow.fixed(_mib, 512 * _kib, clock: () => t);
    for (var i = 0; i < 20; i++) {
      final s = w.sent(512 * _kib, alone: i == 0);
      t += 1000;
      w
        ..passEnded(full: true)
        ..landed(s, 512 * _kib);
    }
    expect(w.window, _mib);
    expect(w.subRead, 512 * _kib);
    expect(w.wantsRtt, isFalse);
  });
}
