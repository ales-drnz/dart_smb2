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
/// and a server that holds each read [extraMicros] before it answers, as
/// many at once as come: the replies come back one after the other, at the
/// rate of the link. An echo is answered at once, so the round trip it
/// measures leaves the server's hold out, as on the benchmark's relay.
final class Link {
  double bytesPerSecond;
  int rttMicros;
  int extraMicros;

  /// When the link has sent the replies queued so far.
  int _free = 0;

  Link(this.bytesPerSecond, this.rttMicros, {this.extraMicros = 0});

  /// When a request for [n] bytes sent at [t] is back.
  int land(int t, int n) {
    final arrive = t + rttMicros ~/ 2 + (n > 0 ? extraMicros : 0);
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

  Bench(
    this.link, {
    Duration timeout = const Duration(seconds: 30),
    int maxReadSize = 0,
  }) {
    w = ReadWindow(
      timeout: timeout,
      maxReadSize: maxReadSize,
      clock: () => now,
    );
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
        final s = w.sent(n);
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

  /// A stream of [seconds] of the link: one read, so the window, not the
  /// reader, is the limit throughout. Returns the rate of its last [last]
  /// seconds, in bytes per second.
  double streamFor(int seconds, {int last = 2}) {
    final until = now + seconds * 1000000;
    final tail = until - last * 1000000;
    var left = true;
    var tailStart = -1;
    var tailBytes = 0;
    w.reading();
    if (w.wantsRtt) echo();
    void refill() {
      var full = false;
      while (left) {
        if (now >= until) {
          left = false;
          break;
        }
        final n = w.subRead;
        if (_inFlight > 0 && _inFlight + n > w.window) {
          full = true;
          break;
        }
        final s = w.sent(n);
        _flying.add((link.land(now, n), s, n));
        _inFlight += n;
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
      if (now >= tail && left) {
        if (tailStart < 0) {
          tailStart = now;
        } else {
          tailBytes += n;
        }
      }
      refill();
    }
    return tailBytes * 1e6 / (now - tailStart);
  }

  /// Waits [micros].
  void idle(int micros) => _at(now + micros);
}

void main() {
  test('starts at 1 MiB and 512 KiB, as the fixed window did', () {
    final b = Bench(Link(12.5e6, 20000));
    expect(b.w.window, pipelineReadWindow);
    expect(b.w.subRead, pipelineSubRead);
  });

  test('waits for four samples and a round trip', () {
    final b = Bench(Link(2.5e6, 10000));
    b.w.reading();
    // Three sub-reads, no echo: the values it starts with.
    for (var i = 0; i < 3; i++) {
      final s = b.w.sent(pipelineSubRead);
      b.idle(250000);
      b.w
        ..passEnded(full: false)
        ..landed(s, pipelineSubRead);
    }
    expect(b.w.window, pipelineReadWindow);
    // A round trip is not enough either.
    b.echo();
    expect(b.w.window, pipelineReadWindow);
    // The fourth sample is.
    final s = b.w.sent(pipelineSubRead);
    b.idle(250000);
    b.w
      ..passEnded(full: false)
      ..landed(s, pipelineSubRead);
    expect(b.w.window, lessThan(pipelineReadWindow));
  });

  group('the profiles of the benchmark', () {
    // Each with the hold of a server that an echo does not show.
    for (final (name, bw, rtt, extra) in [
      ('loopback', 2e9, 100, 0),
      ('lan', 125e6, 500, 5000),
      ('wifi', 37.5e6, 5000, 5000),
      ('far', 12.5e6, 20000, 5000),
    ]) {
      test('$name: 1 MiB, in sub-reads of 128 KiB', () {
        final link = Link(bw, rtt, extraMicros: extra);
        final b = Bench(link);
        final rate = b.streamFor(5);
        expect(b.w.window, pipelineReadWindow);
        expect(b.w.subRead, 128 * _kib);
        expect(rate, greaterThan(0.95 * bw));
      });
    }

    test('slow: 200 ms of the link, in sub-reads of 64 KiB', () {
      // 2.5 MB/s and 10 ms: 375 KB, a whole number of 64 KiB.
      final link = Link(2.5e6, 10000, extraMicros: 5000);
      final b = Bench(link);
      final rate = b.streamFor(30, last: 10);
      expect(b.w.window, 448 * _kib);
      expect(b.w.subRead, 64 * _kib);
      expect(rate, greaterThan(0.97 * link.bytesPerSecond));
    });

    test('wan: 3 × bandwidth × round trip, grown from 1 MiB', () {
      // 125 MB/s and 20 ms: 3 × 2.5 MB, in sub-reads of 512 KiB.
      final link = Link(125e6, 20000);
      final b = Bench(link);
      final rate = b.streamFor(5);
      expect(b.windows.first, pipelineReadWindow);
      expect(b.w.window, inInclusiveRange(7000000, 7500000));
      expect(b.w.subRead, pipelineSubRead);
      expect(rate, greaterThan(0.97 * link.bytesPerSecond));
      // At most twice as large from one landing to the next.
      for (var i = 1; i < b.windows.length; i++) {
        expect(b.windows[i], lessThanOrEqualTo(b.windows[i - 1] * 2));
      }
    });
  });

  test('a slow link does not spiral down', () {
    // A smaller window must not measure a lower bandwidth, which would
    // make it smaller still. 2.5 MB/s, with a server that holds each read
    // 100 ms: 448 KiB, 200 ms of the link, is a little short of the
    // 2.5 MB/s × 110 ms + a sub-read it takes to keep it full, so the
    // window is the limit, and for a minute the window stays put.
    final link = Link(2.5e6, 10000, extraMicros: 100000);
    final b = Bench(link)..streamFor(5);
    final settled = b.w.window;
    b.windows.clear();
    final rate = b.streamFor(60, last: 50);
    expect(b.windows.toSet(), {settled});
    expect(settled, 448 * _kib);
    expect(rate, greaterThan(0.95 * link.bytesPerSecond));
  });

  test('a round trip measured late is bounded by the sub-reads', () {
    // An echo the worker itself was late to read, 1.4 s, on a slow link:
    // 3 × bandwidth × that would keep 10 MB in flight, 4 s of the link
    // ahead of a stat. The first sub-read, 512 KiB, comes back in 220 ms.
    final b = Bench(Link(2.5e6, 10000));
    b.now = 1400000;
    b.w.latency(0);
    b.streamFor(20);
    expect(b.w.window, lessThanOrEqualTo(1536 * _kib));
  });

  test('drops at most by half at a time', () {
    final link = Link(125e6, 20000);
    final b = Bench(link)..streamFor(5);
    link
      ..bytesPerSecond = 2.5e6
      ..rttMicros = 10000;
    // The bandwidth of the faster link counts for 10 s.
    b.streamFor(30);
    for (var i = 1; i < b.windows.length; i++) {
      expect(b.windows[i], greaterThanOrEqualTo(b.windows[i - 1] ~/ 2));
    }
    // And it gets there.
    expect(b.w.window, 448 * _kib);
  });

  test('stays under its ceiling', () {
    // 1.25 GB/s and 100 ms: 125 MB in flight would fill it.
    final b = Bench(Link(1.25e9, 100000))..streamFor(3);
    expect(b.windows.reduce(max), lessThanOrEqualTo(pipelineMaxWindow));
    expect(b.w.window, pipelineMaxWindow);
  });

  test('keeps the window within a quarter of the timeout', () {
    // 1 MB/s and a 1 s round trip, with a 4 s timeout: the last request of
    // a window waits window / 1 MB/s, which must stay well under 4 s.
    const timeout = Duration(seconds: 4);
    final capped = Bench(Link(1e6, 1000000), timeout: timeout)..streamFor(60);
    expect(capped.w.window, lessThanOrEqualTo(1000000));
    final free = Bench(Link(1e6, 1000000), timeout: Duration.zero)
      ..streamFor(60);
    expect(free.w.window, greaterThan(1000000));
    // 100 KB/s with the same timeout: below the usual floor, not below
    // 64 KiB.
    final slow = Bench(Link(100e3, 10000), timeout: timeout)..streamFor(60);
    expect(slow.w.window, inInclusiveRange(64 * _kib, 100000));
  });

  test('a slow reader does not lower it', () {
    final b = Bench(Link(125e6, 20000))..streamFor(5);
    final before = b.w.window;
    // A player that takes 64 KiB every 250 ms, for 20 s: each read is
    // limited by the player, not by the link.
    for (var i = 0; i < 80; i++) {
      b
        ..read(64 * _kib)
        ..idle(250000);
    }
    expect(b.w.window, greaterThanOrEqualTo(before * 0.9));
  });

  test('without a round trip it asks for one, once', () {
    final b = Bench(Link(12.5e6, 20000));
    b.w.reading();
    expect(b.w.wantsRtt, isTrue);
    b.echo();
    expect(b.w.wantsRtt, isFalse);
  });

  test('after 10 s idle it starts again from 1 MiB', () {
    final b = Bench(Link(2.5e6, 10000))..streamFor(10);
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
    // Sized to the link, the window is a whole number of them.
    final b = Bench(Link(125e6, 20000), maxReadSize: 96 * _kib)..streamFor(5);
    expect(b.w.window, greaterThan(pipelineReadWindow));
    expect(b.w.subRead, 96 * _kib);
    expect(b.w.window % b.w.subRead, 0);
  });

  test('a fixed window does not move', () {
    var t = 0;
    final w = ReadWindow.fixed(_mib, 512 * _kib, clock: () => t);
    for (var i = 0; i < 20; i++) {
      final s = w.sent(512 * _kib);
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
