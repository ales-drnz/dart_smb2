// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The read window of a pipelined worker, sized to the link from what its
/// own requests measure: how fast the sub-reads come back, and the round
/// trip of the small requests.
library;

import 'dart:math';

import 'package:meta/meta.dart';

import 'protocol.dart';

/// How long a bandwidth sample counts: long enough to keep the best of a
/// few round trips of a slow link, short enough to follow a link that gets
/// slower.
const int _bandwidthSpan = 2 * 1000000;

/// How long a round trip counts. The smallest one is the link's own; the
/// others carry a queue somewhere.
const int _rttSpan = 10 * 1000000;

/// After this long without a sub-read the estimate starts over: the
/// network may have changed meanwhile (a phone that moved from Wi-Fi to
/// mobile data), and the values that work everywhere are better than an
/// old estimate.
const int _idleReset = 10 * 1000000;

/// The time of the link the window covers at least, in microseconds. The
/// round trip of an echo leaves out the hiccups of the worker, of the
/// server and of the machines, which a fast link (10 Gbit, a loopback)
/// would sit idle through: on a loopback at 1.9 GB/s, a window of
/// 1.5 × bandwidth × round trip + a sub-read, about 300 KiB, streamed at
/// two thirds of the 1 MiB one. 0.4 ms of a link is a wait no stat
/// notices; below 650 MB/s it is less than [pipelineMinWindow] anyway.
const int _hiccup = 400;

/// The bandwidth samples it takes before the window follows them.
const int _samplesNeeded = 4;

/// The window over bandwidth × round trip. Above 1 so that a window that
/// limits the throughput is seen to (each sample is then window / round
/// trip, and the window grows past it); not much above, since every byte
/// of it is a byte a stat waits behind.
const double _gain = 1.5;

/// The bytes of sub-reads a pipelined worker keeps in flight, and the size
/// they are split into, from the bandwidth and the round trip it measures,
/// the way BBR sizes a TCP flight.
///
/// The bandwidth comes from the sub-reads: each records, when it goes out,
/// the bytes delivered so far; when it lands, the bytes delivered since
/// over the time taken is the rate the link carried them at. The time is
/// the longer of the two over which those bytes came: from the landing
/// before it went out to its own, and between the sends of the sub-reads
/// that brought them, so a burst of replies that were waiting in the
/// socket does not count as a fast link. The largest sample of the last
/// 2 s is the bandwidth. A sample counts only when the window was the limit
/// when its sub-read went out, or when it is as high as the bandwidth
/// known: a reader that asks for little (a player in pause) measures
/// itself, not the link, and must not shrink the window.
///
/// The round trip is the smallest of the last 10 s among the small
/// requests answered with no sub-read ahead of them (stats, statvfs,
/// echoes, the echo the worker sends to measure it) and the sub-reads sent
/// alone, less the time their own bytes take at the bandwidth. A request
/// behind sub-reads carries their queue, and would grow the window that
/// made it. When no sample is that recent the last minimum stands: a long
/// stream has nothing in front of it to measure with.
///
/// From them, with bdp = bandwidth × round trip:
///
///     subRead = clamp(pow2floor(bdp), 128 KiB, 512 KiB)
///     window  = clamp(1.5 × bdp + subRead,
///                     max(min(256 KiB, max(64 KiB, bandwidth × 1 s)),
///                         bandwidth × 0.4 ms),
///                     16 MiB)
///
/// and the window drops by half at most per landing, so the throughput
/// does not swing, stays under a quarter of what the link carries within
/// the timeout (libsmb2 times a request from when it is queued, so the
/// last of a window waits window / bandwidth), and holds at least 64 KiB.
/// The sub-read is no larger than the window, nor than the server's
/// MaxReadSize.
///
/// Until it has 4 bandwidth samples and a round trip, and again after
/// 10 s without a sub-read, the window is 1 MiB and the sub-reads
/// [pipelineSubRead]: the fixed values of the releases before, which keep
/// the throughput of every link up to 1 MiB of bandwidth × round trip.
///
/// The clock is in microseconds, and injected so the tests drive it.
@internal
final class ReadWindow {
  /// Whether it follows the link; a fixed window never moves.
  final bool adaptive;

  /// The timeout of a request, in microseconds; 0 for none.
  final int _timeout;

  /// The largest sub-read, and the size until the link is measured.
  final int _maxSubRead;

  /// The server's MaxReadSize; 0 when unknown.
  final int _maxReadSize;

  final int Function() _clock;

  int _window;
  int _subRead;

  final _Extreme _bandwidth = _Extreme(_bandwidthSpan, largest: true);
  final _Extreme _rtt = _Extreme(_rttSpan, largest: false);

  /// Bandwidth samples taken since the estimate started.
  int _samples = 0;

  /// Bytes landed so far, the time of the last landing, and when the sub-
  /// read that landed last was sent.
  int _delivered = 0;
  int _deliveredAt = 0;
  int _firstSentAt = 0;

  /// Sub-reads in flight, and when one last went out or came back.
  int _inFlight = 0;
  int _lastActivity = 0;

  /// The sub-reads sent in the current pass of the worker's sends.
  final List<ReadSample> _pass = [];

  /// A window sized to the link, whose requests time out after [timeout]
  /// (zero for never), with sub-reads of [maxSubRead] at most and of the
  /// server's [maxReadSize] (0 when unknown); [clock] counts microseconds.
  ReadWindow({
    Duration timeout = Duration.zero,
    int maxSubRead = pipelineSubRead,
    int maxReadSize = 0,
    int Function()? clock,
  }) : adaptive = true,
       _timeout = timeout.inMicroseconds,
       _maxSubRead = maxSubRead,
       _maxReadSize = maxReadSize,
       _clock = clock ?? _stopwatch,
       _window = pipelineReadWindow,
       _subRead = maxSubRead;

  /// A window of [window] bytes and sub-reads of [subRead], whatever the
  /// link: for the tests and the benchmarks.
  ReadWindow.fixed(
    int window,
    int subRead, {
    int maxReadSize = 0,
    int Function()? clock,
  }) : adaptive = false,
       _timeout = 0,
       _maxSubRead = subRead,
       _maxReadSize = maxReadSize,
       _clock = clock ?? _stopwatch,
       _window = window,
       _subRead = subRead;

  /// The bytes of sub-reads to keep in flight at most.
  int get window => _window;

  /// The size of the next sub-reads.
  int get subRead => _maxReadSize > 0 ? min(_subRead, _maxReadSize) : _subRead;

  /// The clock, in microseconds.
  int get now => _clock();

  /// The bandwidth measured, in bytes per second; null before a sample.
  double? get bandwidth => _bandwidth.value(now);

  /// The round trip measured, in microseconds; null before a sample.
  double? get rtt => _rtt.value(now);

  /// Whether it has no round trip to size the window with: the worker
  /// sends an echo to measure one.
  bool get wantsRtt => adaptive && _rtt.value(now) == null;

  /// A read is about to be split: an estimate older than 10 s of idle is
  /// forgotten, and with it a round trip measured before.
  void reading() {
    if (!adaptive || _inFlight > 0 || _samples == 0) return;
    final t = now;
    if (t - _lastActivity < _idleReset) return;
    _samples = 0;
    _bandwidth.clear();
    _rtt.forgetStale(t);
    _window = pipelineReadWindow;
    _subRead = _maxSubRead;
  }

  /// A sub-read of [n] bytes goes out, with no other request in flight on
  /// the connection when [alone]; the sample is handed back to [landed].
  ReadSample sent(int n, {required bool alone}) {
    final t = now;
    if (_inFlight == 0) {
      // Nothing is landing: the next interval starts now, not at the last
      // landing, which may be long ago.
      _deliveredAt = t;
      _firstSentAt = t;
    }
    _inFlight++;
    _lastActivity = t;
    final s = ReadSample._(t, alone, _delivered, _deliveredAt, _firstSentAt);
    if (adaptive) _pass.add(s);
    return s;
  }

  /// The worker stopped sending: with [full], because the window had no
  /// room left, so the sub-reads it sent were limited by the window;
  /// otherwise because it had nothing left to send.
  void passEnded({required bool full}) {
    if (full) {
      for (final s in _pass) {
        s._windowLimited = true;
      }
    }
    _pass.clear();
  }

  /// The sub-read of [s] came back with [got] bytes: 0 at the end of the
  /// file, or when it failed.
  void landed(ReadSample s, int got) {
    final t = now;
    _inFlight--;
    _lastActivity = t;
    _delivered += got;
    _deliveredAt = t;
    _firstSentAt = s._sentAt;
    if (!adaptive || got <= 0) return;

    final known = _bandwidth.value(t);
    final interval = max(s._sentAt - s._firstSentAt, t - s._deliveredAt);
    // No guard against an interval shorter than the round trip, as TCP's
    // BBR has: the round trip measured here carries the worker's own
    // latency, which on a fast link is most of it, and the guard would
    // throw away every true sample there. The interval above already
    // spans a burst of replies that waited in the socket.
    if (interval > 0) {
      final rate = (_delivered - s._delivered) * 1e6 / interval;
      if (s._windowLimited || known == null || rate >= known) {
        _bandwidth.add(t, rate);
        _samples++;
      }
    }
    if (s._alone && known != null) {
      final own = t - s._sentAt - got * 1e6 / known;
      if (own > 0) _rtt.add(t, own);
    }
    _update(t);
  }

  /// A small request queued at [sentAt], with no sub-read ahead of it, was
  /// answered: its time is a round trip.
  void latency(int sentAt) {
    if (!adaptive) return;
    final t = now;
    final took = t - sentAt;
    if (took <= 0) return;
    _rtt.add(t, took.toDouble());
    _update(t);
  }

  /// The window and the sub-reads for the estimate at [t].
  void _update(int t) {
    final bw = _bandwidth.value(t);
    final rtt = _rtt.value(t);
    if (_samples < _samplesNeeded || bw == null || rtt == null) return;
    final bdp = bw * rtt / 1e6;
    final sub = _clamp(
      _pow2Floor(bdp.round()),
      min(pipelineMinSubRead, _maxSubRead),
      _maxSubRead,
    );
    final floor = max(
      min(pipelineMinWindow, max(pipelineWindowFloor, bw.round())),
      (bw * _hiccup / 1e6).round(),
    );
    var w = _clamp((_gain * bdp + sub).round(), floor, pipelineMaxWindow);
    w = max(w, _window ~/ 2);
    if (_timeout > 0) w = min(w, (bw * _timeout / 1e6 / 4).round());
    w = max(w, pipelineWindowFloor);
    _window = w;
    _subRead = min(sub, _pow2Floor(w));
  }
}

/// A sub-read in flight, as [ReadWindow.sent] saw it go out.
@internal
final class ReadSample {
  final int _sentAt;
  final bool _alone;

  /// The bytes delivered when it went out, when the last of them landed,
  /// and when the sub-read that brought them was sent.
  final int _delivered;
  final int _deliveredAt;
  final int _firstSentAt;

  /// Whether the window was full once it was sent.
  bool _windowLimited = false;

  ReadSample._(
    this._sentAt,
    this._alone,
    this._delivered,
    this._deliveredAt,
    this._firstSentAt,
  );
}

/// The largest or the smallest of the samples of the last [span]
/// microseconds, kept in ten slots of a tenth of it each; with none that
/// recent, the last value it had.
final class _Extreme {
  final int span;
  final bool largest;

  /// (start of the slot, its extreme), oldest first.
  final List<(int, double)> _slots = [];
  double? _last;

  _Extreme(this.span, {required this.largest});

  void add(int t, double v) {
    _expire(t);
    if (_slots.isNotEmpty && t - _slots.last.$1 < span ~/ 10) {
      final (start, old) = _slots.removeLast();
      _slots.add((start, _pick(old, v)));
    } else {
      _slots.add((t, v));
    }
    _last = _slots.map((s) => s.$2).reduce(_pick);
  }

  double? value(int t) {
    _expire(t);
    if (_slots.isEmpty) return _last;
    return _last = _slots.map((s) => s.$2).reduce(_pick);
  }

  /// Forgets the last value when no sample is recent.
  void forgetStale(int t) {
    _expire(t);
    if (_slots.isEmpty) _last = null;
  }

  void clear() {
    _slots.clear();
    _last = null;
  }

  double _pick(double a, double b) =>
      largest ? (a > b ? a : b) : (a < b ? a : b);

  void _expire(int t) => _slots.removeWhere((s) => t - s.$1 > span);
}

int _clamp(int v, int lo, int hi) => v < lo ? lo : (v > hi ? hi : v);

/// The largest power of two up to [n], or 0.
int _pow2Floor(int n) => n <= 0 ? 0 : 1 << (n.bitLength - 1);

final Stopwatch _watch = Stopwatch()..start();
int _stopwatch() => _watch.elapsedMicroseconds;
