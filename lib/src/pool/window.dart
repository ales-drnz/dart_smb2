// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// How many bytes the pipelined workers of a pool keep in flight: one window
/// for each direction of the link, shared by all of them and sized by how
/// long an echo waits behind it.
library;

import 'dart:developer' show Timeline;
import 'dart:ffi';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'protocol.dart';

/// What the lines of a pool share about the link they are all on: the window
/// of each direction, the round trip and which lines move bytes.
///
/// The bytes in flight fill the queue of the link, whichever line they are
/// on, and every short call waits behind that queue. So the window is the
/// pool's, each line that moves bytes gets an equal part, and what sizes it
/// is that wait itself. While bytes move, one line at a time sends an echo
/// behind them; its time, less the round trip, is the wait of any stat:
///
/// - under the target, and with the window full, the window grows: it
///   doubles until the first echo over the target, then goes up by 15%, and
///   by 3% once the wait is over half the target;
/// - over it on two echoes in a row (one alone may have waited for a packet
///   sent again), it shrinks, by 40% at most, unless it still doubles and
///   the wait is getting shorter by itself;
/// - reads of whole files alone may wait for four of the smallest parts,
///   which on a slow link is more than the target;
/// - over it at the smallest window, the wait is not the pool's: the route
///   is longer now, or others use the link. It counts as the round trip for
///   the next 30 seconds, and is then looked at again.
///
/// An echo and not the time of the reads, which a slow disk makes long too,
/// where a smaller window would only make it worse.
///
/// The state is native memory that the isolates read and write with no lock,
/// a word at a time. Two that step the window at once make one step of the
/// two, and the next echo corrects it.
@internal
final class LinkBoard {
  final Pointer<Int64> _m;
  final int Function() _clock;

  /// The board at [address], which [allocate] gave; [clock] counts
  /// microseconds, the same in every isolate.
  LinkBoard(int address, {int Function()? clock})
    : _m = Pointer<Int64>.fromAddress(address),
      _clock = clock ?? _monotonic;

  static int _monotonic() => Timeline.now;

  /// The boards given back, for the pools to come. They are not freed: the
  /// isolate of a worker stuck on a dead line may outlive its pool, and
  /// write once more. What it writes there costs another pool one step.
  static final List<int> _idle = [];

  /// The address of a new board for [lines] workers, [maxLines] at most.
  static int allocate(int lines) {
    final address = _idle.isEmpty
        ? malloc<Int64>(_slots + 2 * maxLines).address
        : _idle.removeLast();
    final m = Pointer<Int64>.fromAddress(address);
    for (var i = 0; i < _slots + 2 * maxLines; i++) {
      m[i] = 0;
    }
    m[_lines] = min(lines, maxLines);
    LinkBoard(address)._restart();
    return address;
  }

  /// Gives back the board at [address], once its pool is done.
  static void giveBack(int address) => _idle.add(address);

  /// The most lines it tells apart; those after share a place with them.
  static const int maxLines = 64;

  // The words of the state.
  static const _lines = 0;

  /// The round trip, 0 before one is known: the shortest seen, or the
  /// longer one that the smallest window still waits.
  static const _base = 1;

  /// When the window last changed: an echo sent before says nothing of it.
  static const _changedAt = 2;

  /// When the echo in flight went out; 0 for none.
  static const _probeAt = 3;

  /// When a line last moved bytes.
  static const _activeAt = 4;

  /// Two words each, the reads and the writes: the window; whether it still
  /// doubles; and whether a line had more to send than its part let it.
  static const _window = 6, _startup = 8, _limited = 10;

  /// The shortest round trip seen, and when [_base] was made longer.
  static const _shortest = 12, _raisedAt = 13;

  /// Two words, the reads and the writes: whether the echo before found the
  /// window as small as it goes, and too long a wait already.
  static const _smallest = 14;

  /// Two words, the reads and the writes: the time of the echo before, 0
  /// when no byte moved that way behind it. A wait behind the writes says
  /// nothing of the reads that follow.
  static const _last = 16;

  /// When a line last moved bytes of a read that is no part of a whole one.
  static const _apart = 18;

  /// The least time a byte of the reads has taken at a full window, in
  /// millionths of a microsecond; 0 before one is known. What the link
  /// carries: a wait that is longer than it says is not of the bytes.
  static const _pace = 19;

  /// When each line last moved bytes, two words for each.
  static const _slots = 20;

  /// The clock, in microseconds.
  int get now => _clock();

  /// The round trip, in microseconds; 0 when it is not known.
  int get roundTrip => _m[_base];

  /// The window of the pool, in bytes.
  int window({required bool write}) => _m[_window + _dir(write)];

  static int _dir(bool write) => write ? 1 : 0;

  void _restart() {
    _m[_base] = _m[_shortest] = _m[_changedAt] = _m[_pace] = 0;
    for (var d = 0; d < 2; d++) {
      _m[_window + d] = _firstWindow;
      _m[_startup + d] = 1;
      _m[_limited + d] = _m[_smallest + d] = _m[_last + d] = 0;
    }
  }

  /// [line] is about to move bytes. After a long pause of every line the
  /// link may be another one (a phone that left the Wi-Fi): what was learned
  /// of it is forgotten.
  void starting(int line, {required bool write, bool whole = false}) {
    moved();
    active(line, write: write, whole: whole);
  }

  /// [line] moves bytes, [whole] when they are of a file or a range that is
  /// read in one call.
  void active(int line, {required bool write, bool whole = false}) {
    final t = now;
    if (!write && !whole) _m[_apart] = t;
    _m[_activeAt] = t;
    _m[_slots + 2 * (line % maxLines) + _dir(write)] = t;
  }

  /// Bytes moved that the window does not count, as the first ones of a
  /// whole file: the link is no more at rest than behind a part of it.
  void moved() {
    final t = now, at = _m[_activeAt];
    if (at != 0 && t - at > _idleReset) _restart();
    _m[_activeAt] = t;
  }

  /// The lines that moved bytes lately, among which the window is split.
  int sharers({required bool write}) {
    final since = now - max(_lately, 3 * _m[_base]);
    var n = 0;
    for (var i = _slots + _dir(write); i < _slots + 2 * _m[_lines]; i += 2) {
      if (_m[i] > since) n++;
    }
    return max(1, n);
  }

  /// The parts the window of that direction is split into, two at least for
  /// each line that moves bytes: with one, a line rests between a part and
  /// the next.
  int parts({required bool write}) =>
      !write && _m[_base] != 0 && _m[_base] < _shortTrip
      ? min(_partsPerShortTrip * sharers(write: write), _partsPerWindow)
      : _partsPerWindow;

  /// A line had more to send than its part of the window.
  void limited({required bool write}) => _m[_limited + _dir(write)] = 1;

  /// A small request with nothing ahead of it on its line took [took].
  void quiet(int took) {
    if (took <= 0) return;
    if (_m[_base] == 0 || took < _m[_base]) _m[_base] = took;
    if (_m[_shortest] == 0 || took < _m[_shortest]) _m[_shortest] = took;
  }

  /// Whether the window of that direction still looks for its size.
  bool startup({required bool write}) => _m[_startup + _dir(write)] != 0;

  /// [bytes] sent together, with nothing ahead of them on their line, took
  /// [took] to be there: the link carries as many in what the round trip
  /// leaves of it. A window that still looks for its size starts from there,
  /// rather than double from [_firstWindow] a round trip at a time, though
  /// no larger than what there is to move, [of] bytes: the window sizes the
  /// parts too, and a server answers a large one only once it has it all.
  ///
  /// It never shrinks for it: a server that has rested sends the first bytes
  /// in several round trips, which tells of its TCP and not of the link.
  void carried(int bytes, int took, {required int of, required bool write}) {
    final base = _m[_base], d = _dir(write);
    if (base == 0 || took <= 0 || _m[_startup + d] == 0) return;
    // The round trip is shorter than thought: a new route.
    if (took < base) return quiet(took);
    // Others fill the link, and the round trip known has their bytes in it.
    if (base > _m[_shortest]) return;
    // The round trip is never known to the last part of it.
    final rest = max(took - base, max(1, took ~/ 4));
    final wanted = min(bytes * (base + _targetFor(base)) ~/ rest, of);
    if (wanted > _m[_window + d]) {
      _m[_window + d] = min(wanted, pipelineMaxWindow);
      // It was the smaller one that left no room.
      _m[_limited + d] = 0;
    }
  }

  /// The wait behind the window aimed at, on a link of round trip [base]:
  /// less than 4 ms on a line of a tenth of one, a loopback or 10 GbE, and
  /// half the round trip at least, as the window follows an echo sent a
  /// round trip ago, and a smaller target would have it swing.
  static int _targetFor(int base) =>
      max(min(_target, max(1000, 8 * base)), base ~/ 2);

  /// When the echo that a line is to send now goes out, for [echoed]; null
  /// when one is in flight, or just was. One lost with its line is given up
  /// after a while.
  int? takeProbe() {
    final t = now;
    final at = _m[_probeAt];
    if (at != 0 && t - at < _probeLimit) return null;
    if (t - _m[_changedAt] < _probeEvery) return null;
    return _m[_probeAt] = t;
  }

  /// The echo sent at [sentAt] is back, or has failed when [ok] is false.
  void echoed(int sentAt, {bool ok = true}) {
    if (_m[_probeAt] == sentAt) _m[_probeAt] = 0;
    if (!ok || sentAt < _m[_changedAt]) return;
    final t = now;
    final took = t - sentAt;
    quiet(took);
    if (_m[_base] > _m[_shortest] && t - _m[_raisedAt] > _raisedFor) {
      _m[_base] = _m[_shortest];
    }
    for (final write in const [false, true]) {
      final moved = _moving(write: write, since: sentAt);
      if (moved) _step(took, _m[_last + _dir(write)], write);
      _m[_last + _dir(write)] = moved ? took : 0;
    }
    _m[_changedAt] = t;
  }

  /// Whether some line moved bytes that way since [since].
  bool _moving({required bool write, required int since}) {
    for (var i = _slots + _dir(write); i < _slots + 2 * _m[_lines]; i += 2) {
      if (_m[i] >= since) return true;
    }
    return false;
  }

  /// One step of a window after an echo that took [took], the one before it
  /// having taken [last], or 0.
  void _step(int took, int last, bool write) {
    final d = _dir(write);
    final base = _m[_base];
    final least = min(took, last);
    var target = _targetFor(base);
    if (!write && last != 0 && _m[_limited + d] != 0 && _m[_startup + d] == 0) {
      // The echo goes out as a part has come back, before the next one.
      final whole = _m[_window + d];
      final part = max(_minPart, _pow2Floor(whole ~/ parts(write: write)));
      final pace = least * 1000000 ~/ max(_minPart, whole - part);
      if (_m[_pace] == 0 || pace < _m[_pace]) _m[_pace] = pace;
    }
    if (!write && now - _m[_apart] > _lately) {
      // Only whole files on the way. On a slow link the smallest part takes
      // longer than the wait aimed at: with two of them in flight the link
      // rests between one and the next. The wait is of four, at the pace the
      // link has shown: with room for two and a half it was 3% idle. Next to
      // a stream it stays short.
      target = max(target, 4 * _minPart * _m[_pace] ~/ 1000000);
    }
    final floor = 2 * _minPart * sharers(write: write);
    var w = _m[_window + d].toDouble();
    // The TCP of a server that has only taken bytes so far sends the first
    // ones slowly, and each echo then waits less than the one before with no
    // change of the window: a smaller one would keep TCP slow.
    final settling = _m[_startup + d] != 0 && took < last - last ~/ 8;
    if (least - base >= target && !settling) {
      _m[_startup + d] = 0;
      // The first echo at the smallest window waited behind the bytes of the
      // larger one before it.
      final smallest = w <= floor;
      if (smallest && _m[_smallest + d] != 0) {
        _m[_base] = least;
        _m[_raisedAt] = now;
        if (!write) _m[_pace] = 0;
        // From there it has to find its size anew.
        _m[_startup + d] = 1;
      }
      _m[_smallest + d] = smallest ? 1 : 0;
      w *= max(0.6, 1 - 0.5 * (1 - target / (least - base)));
    } else {
      _m[_smallest + d] = 0;
      if (took - base < target && _m[_limited + d] != 0) {
        final low = took - base < target ~/ 2;
        w *= low ? (_m[_startup + d] != 0 ? 2 : 1.15) : 1.03;
      }
    }
    _m[_limited + d] = 0;
    _m[_window + d] = min(max(w.round(), floor), pipelineMaxWindow);
  }
}

/// The window before the first echo is back: with four lines, two parts of
/// 32 KiB on each.
const int _firstWindow = 256 * 1024;

/// The wait behind the window it aims at, in microseconds: half the round
/// trip where that is more.
const int _target = 4000;

/// The smallest part of a transfer: below it the cost of each request shows.
const int _minPart = 16 * 1024;

/// The parts the pool's window is split into: a server and the hops between
/// answer a few large requests slower than many small ones of the same
/// bytes, and an echo waits behind the part being sent.
const int _partsPerWindow = 8;

/// The parts of the reads of each line on a round trip under [_shortTrip]: as
/// few as keep one on the way while the other is asked for. A server with a
/// slow CPU pays for each request, and there what an echo waits behind is
/// their number, not their bytes: with eight, a smaller window made the parts
/// smaller, the requests more and the wait no shorter, down to the smallest
/// window and a third of the speed.
const int _partsPerShortTrip = 2;

/// The round trip, in microseconds, under which the cost of a request shows
/// next to it. On a longer one two parts leave the link idle in between.
const int _shortTrip = 2000;

/// How long after its last bytes a line keeps its part of the window, in
/// microseconds: three round trips where that is more.
const int _lately = 250000;

/// The pause between two echoes, in microseconds.
const int _probeEvery = 1000;

/// How long the echo in flight keeps the others from sending one.
const int _probeLimit = 2 * 1000000;

/// How long a round trip that got longer is taken for true.
const int _raisedFor = 30 * 1000000;

/// The pause of every line after which the link is measured again.
const int _idleReset = 10 * 1000000;

/// What one worker keeps in flight in one direction: its part of the
/// [LinkBoard]'s window, or a fixed size.
@internal
final class LaneWindow {
  /// The shared state; null for a fixed window.
  final LinkBoard? board;

  /// The worker's place on the [board].
  final int line;

  /// Whether it is the one of the writes.
  final bool write;

  /// The largest part, and the server's limit for one; 0 when unknown.
  final int _maxPart, _maxSize;
  final int _fixed;

  /// The part of the worker [line] in the window of [board]; its requests
  /// are of [maxPart] bytes at most, and of [maxSize], the server's limit (0
  /// when unknown).
  LaneWindow(
    LinkBoard this.board,
    this.line, {
    required this.write,
    int maxPart = pipelineSubRead,
    int maxSize = 0,
  }) : _maxPart = maxPart,
       _maxSize = maxSize,
       _fixed = 0;

  /// A window of [window] bytes and requests of [part], whatever the link:
  /// for the tests and the benchmarks.
  LaneWindow.fixed(int window, int part, {required this.write, int maxSize = 0})
    : board = null,
      line = 0,
      _maxPart = part,
      _maxSize = maxSize,
      _fixed = window;

  /// The bytes to keep in flight at most, and the size of the next request.
  ({int window, int part}) get room {
    final board = this.board;
    final int window;
    var part = _maxPart;
    if (board == null) {
      window = _fixed;
    } else {
      final whole = board.window(write: write);
      window = whole ~/ board.sharers(write: write);
      part = min(
        part,
        max(_minPart, _pow2Floor(whole ~/ board.parts(write: write))),
      );
    }
    if (_maxSize > 0) part = min(part, _maxSize);
    return (window: max(window, part), part: part);
  }
}

/// The largest power of two up to [n], or 0.
int _pow2Floor(int n) => n <= 0 ? 0 : 1 << (n.bitLength - 1);
