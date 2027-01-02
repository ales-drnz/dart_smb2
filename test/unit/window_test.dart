// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The window the pipelined workers of a pool share: driven here through a
/// simulated link and a fake clock, so every step is exact.
library;

import 'dart:math';

// ignore: implementation_imports, the window is package-internal
import 'package:dart_smb2/src/pool/protocol.dart';
// ignore: implementation_imports, the window is package-internal
import 'package:dart_smb2/src/pool/window.dart';
import 'package:test/test.dart';

const _kib = 1024;
const _mib = 1024 * 1024;

/// A link of [bytesPerSecond] with a round trip of [rtt] microseconds, whose
/// queue is one for every line, and a pool of [lines] pipelined workers that
/// all have more to read than their window lets them.
final class Sim {
  double bytesPerSecond;
  int rtt;
  final int lines;

  /// Whether they read whole files.
  bool whole;

  /// What the server takes for each request, one at a time, in microseconds.
  int cost = 0;

  /// When the server has served what is queued so far.
  int _served = 0;

  int now = 1000000;
  late final int address = LinkBoard.allocate(lines);
  late final LinkBoard board = LinkBoard(address, clock: () => now);
  late final List<LaneWindow> lanes = [
    for (var i = 0; i < lines; i++) LaneWindow(board, i, write: false),
  ];
  late final List<int> inFlight = List.filled(lines, 0);

  /// (when, what): the replies on their way.
  final List<(int, void Function())> _events = [];

  /// When the link has sent what is queued so far.
  int _free = 0;
  int delivered = 0;

  /// What each echo took.
  final List<int> echoes = [];

  Sim(this.bytesPerSecond, this.rtt, {this.lines = 4, this.whole = false});

  void _send(int bytes, void Function() back) {
    _served = max(now + rtt ~/ 2, _served) + cost;
    final start = max(_served, _free);
    _free = start + (bytes * 1e6 / bytesPerSecond).round();
    _events.add((_free + rtt - rtt ~/ 2, back));
  }

  void _refill(int i) {
    while (true) {
      final room = lanes[i].room;
      if (inFlight[i] > 0 && inFlight[i] + room.part > room.window) {
        board.limited(write: false);
        return;
      }
      final n = room.part;
      inFlight[i] += n;
      _send(n, () {
        inFlight[i] -= n;
        delivered += n;
        board.active(i, write: false, whole: whole);
        _probe();
        _refill(i);
      });
    }
  }

  void _probe() {
    final at = board.takeProbe();
    if (at == null) return;
    _send(0, () {
      echoes.add(now - at);
      board.echoed(at);
    });
  }

  void start() {
    board.quiet(rtt);
    for (var i = 0; i < lines; i++) {
      board.starting(i, write: false, whole: whole);
      _refill(i);
    }
  }

  /// Runs for [micros] and returns the part of the link it filled and the
  /// median of what the echoes took.
  (double, int) run(int micros) {
    final end = now + micros;
    final before = delivered;
    echoes.clear();
    while (true) {
      var next = 0;
      for (var i = 1; i < _events.length; i++) {
        if (_events[i].$1 < _events[next].$1) next = i;
      }
      if (_events.isEmpty || _events[next].$1 > end) break;
      final (at, back) = _events.removeAt(next);
      now = max(now, at);
      back();
    }
    now = end;
    final sorted = [...echoes]..sort();
    return (
      (delivered - before) / (bytesPerSecond * micros / 1e6),
      sorted.isEmpty ? 0 : sorted[sorted.length ~/ 2],
    );
  }
}

void main() {
  // The links of benchmark/netem, and a 10 Gbit one.
  for (final (name, rate, rtt) in const [
    ('10 Gbit, 0.1 ms', 1.2e9, 100),
    ('1 Gbit, 0.5 ms', 120e6, 500),
    ('300 Mbit, 5 ms', 36e6, 5000),
    ('100 Mbit, 20 ms', 12e6, 20000),
    ('1 Gbit, 20 ms', 120e6, 20000),
  ]) {
    for (final lines in const [1, 4]) {
      test('$name, $lines at once: full, with a short wait', () {
        final sim = Sim(rate, rtt, lines: lines)..start();
        sim.run(2000000);
        final (filled, wait) = sim.run(3000000);
        expect(filled, greaterThan(0.95));
        // The target, and as much again for the swing around it.
        expect(wait, lessThan(rtt + max(2 * 4000, rtt)));
      });
    }
  }

  test('a slow link gets little more than the smallest window', () {
    final sim = Sim(2.5e6, 10000)..start();
    sim.run(3000000);
    final (filled, wait) = sim.run(3000000);
    expect(filled, greaterThan(0.95));
    // The smallest, 128 KiB, is 52 ms of this link: twice that at most.
    expect(sim.board.window(write: false), lessThan(256 * _kib));
    expect(wait, lessThan(105000));
  });

  for (final lines in const [1, 4]) {
    test('whole files fill a slow link, $lines at once', () {
      final sim = Sim(2.5e6, 10000, lines: lines, whole: true)..start();
      sim.run(3000000);
      final (filled, wait) = sim.run(3000000);
      expect(filled, greaterThan(0.99));
      // The smallest part takes 6.6 ms there.
      if (lines == 1) expect(wait, lessThan(10000 + 3 * 6600));
    });
  }

  for (final (name, rate, from, to) in const [
    ('100 Mbit, 2 ms to 60', 12e6, 2000, 60000),
    ('100 Mbit, 20 ms to 40', 12e6, 20000, 40000),
    ('20 Mbit, 10 ms to 60', 2.5e6, 10000, 60000),
  ]) {
    test('one whole file fills a route that got longer, $name', () {
      final sim = Sim(rate, from, lines: 1, whole: true)..start();
      sim.run(3000000);
      sim.rtt = to;
      sim.run(6000000);
      final (filled, _) = sim.run(3000000);
      expect(filled, greaterThan(0.95));
    });
  }

  for (final whole in const [false, true]) {
    for (final lines in const [1, 4]) {
      test('a server slow at each request still fills a LAN, '
          '${whole ? 'whole files' : 'streams'}, $lines at once', () {
        final sim = Sim(120e6, 500, lines: lines, whole: whole)
          // Four lines have four times the requests.
          ..cost = lines == 1 ? 500 : 250
          ..start();
        sim.run(1000000);
        final (filled, wait) = sim.run(3000000);
        expect(filled, greaterThan(0.95));
        expect(wait, lessThan(500 + 2 * 4000));
      });
    }
  }

  test('a stream next to whole files has the short wait back', () {
    final sim = Sim(2.5e6, 10000, lines: 1, whole: true)..start();
    sim.run(3000000);
    sim.whole = false;
    sim.run(1000000);
    final (_, wait) = sim.run(3000000);
    expect(wait, lessThan(10000 + 2 * 6600));
  });

  test('bytes outside the window are no pause of the link', () {
    final sim = Sim(2.5e6, 10000, lines: 1)..start();
    sim.run(3000000);
    // Whole files that one or two requests bring, for longer than the pause
    // after which the link is measured again: here that would be behind
    // their bytes.
    for (var i = 0; i < 8; i++) {
      sim.now += 2000000;
      sim.board.moved();
    }
    sim.board.starting(0, write: false);
    expect(sim.board.roundTrip, 10000);
    // A real one still is, whichever bytes come first after it.
    sim.now += 11000000;
    sim.board.moved();
    sim.board.starting(0, write: false);
    expect(sim.board.roundTrip, 0);
  });

  test('a link that gets slower shrinks the window, and back', () {
    final sim = Sim(120e6, 500)..start();
    sim.run(2000000);
    sim.bytesPerSecond = 12e6;
    sim.run(4000000);
    // Little more than the smallest, 128 KiB.
    expect(sim.board.window(write: false), lessThan(256 * _kib));
    sim.bytesPerSecond = 120e6;
    sim.run(2000000);
    final (filled, _) = sim.run(1000000);
    expect(filled, greaterThan(0.95));
  });

  test('a longer route is learned, and the link stays full', () {
    final sim = Sim(12e6, 2000)..start();
    sim.run(2000000);
    sim.rtt = 60000;
    sim.run(6000000);
    expect(sim.board.roundTrip, greaterThan(30000));
    final (filled, _) = sim.run(3000000);
    expect(filled, greaterThan(0.9));
    // And a shorter one, once the longer is looked at again.
    sim.rtt = 2000;
    sim.run(33000000);
    final (still, wait) = sim.run(3000000);
    expect(still, greaterThan(0.95));
    expect(wait, lessThan(20000));
  });

  test('the window stays within its limit', () {
    final sim = Sim(1.2e9, 200000, lines: 1)..start();
    sim.run(20000000);
    expect(sim.board.window(write: false), pipelineMaxWindow);
  });

  group('the board', () {
    late int now;
    late LinkBoard board;

    setUp(() {
      now = 1000000;
      board = LinkBoard(LinkBoard.allocate(4), clock: () => now);
    });

    test('splits the window among the lines that move bytes that way', () {
      final lane = LaneWindow(board, 0, write: false);
      expect(lane.room, (window: 256 * _kib, part: 32 * _kib));
      for (var i = 0; i < 4; i++) {
        board.active(i, write: false);
      }
      expect(lane.room, (window: 64 * _kib, part: 32 * _kib));
      // The writes have a window of their own.
      expect(LaneWindow(board, 0, write: true).room.window, 256 * _kib);
      // One that stopped gives its part back.
      now += 300000;
      board.active(0, write: false);
      expect(lane.room.window, 256 * _kib);
    });

    test('lets one echo out at a time, and gives up on one that is lost', () {
      final first = board.takeProbe();
      expect(first, now);
      now += 10000;
      expect(board.takeProbe(), isNull);
      now += 2000000;
      final second = board.takeProbe();
      expect(second, now);
      // The first one back at last does not end the second.
      board.echoed(first!, ok: false);
      now += 10000;
      expect(board.takeProbe(), isNull);
      board.echoed(second!, ok: false);
      expect(board.takeProbe(), now);
    });

    test('one slow echo alone does not shrink the window', () {
      board
        ..quiet(500)
        ..active(0, write: false);
      void echo(int took) {
        now += 5000;
        final at = board.takeProbe()!;
        now += took;
        board
          ..active(0, write: false)
          ..echoed(at);
      }

      echo(600);
      final before = board.window(write: false);
      echo(50000);
      expect(board.window(write: false), before);
      echo(50000);
      expect(board.window(write: false), lessThan(before));
      expect(board.window(write: true), 256 * _kib);
    });

    test('a wait behind the writes is not one of the reads after them', () {
      board.quiet(20000);
      void echo(int took, {required bool write}) {
        now += 5000;
        final at = board.takeProbe()!;
        now += took;
        board
          ..limited(write: write)
          ..active(0, write: write)
          ..echoed(at);
      }

      echo(60000, write: true);
      echo(60000, write: true);
      final before = board.window(write: false);
      // The first echo behind the reads fills the server's side of the link.
      echo(41000, write: false);
      expect(board.window(write: false), before);
      // The window still doubles, as in a pool that has not written.
      echo(21000, write: false);
      expect(board.window(write: false), 2 * before);
      // Two in a row behind the reads do count.
      echo(60000, write: false);
      echo(60000, write: false);
      expect(board.window(write: false), lessThan(2 * before));
    });

    test('a wait that gets shorter by itself does not shrink a new window', () {
      board.quiet(20000);
      void echo(int took) {
        now += 5000;
        final at = board.takeProbe()!;
        now += took;
        board
          ..limited(write: false)
          ..active(0, write: false)
          ..echoed(at);
      }

      // The first reads of a line that has only written, on 100 Mbit/s.
      final before = board.window(write: false);
      [60000, 41000, 32000].forEach(echo);
      expect(board.window(write: false), before);
      echo(21000);
      expect(board.window(write: false), 2 * before);
      // Once a wait that stays has shrunk it, a shorter one goes on.
      echo(60000);
      echo(60000);
      final shrunk = board.window(write: false);
      expect(shrunk, lessThan(2 * before));
      echo(41000);
      expect(board.window(write: false), lessThan(shrunk));
    });

    test('starts from what the first bytes together show of the link', () {
      int after(int bytes, int took, {int of = 1 << 40}) {
        board = LinkBoard(LinkBoard.allocate(4), clock: () => now)
          ..quiet(20000)
          ..carried(bytes, took, of: of, write: false);
        return board.window(write: false);
      }

      // 1 MiB in 10 ms over the round trip is 100 MiB/s, of which 30 ms are
      // on the way: the round trip and the wait aimed at.
      expect(after(_mib, 30000), _mib * 30000 ~/ 10000);
      expect(board.window(write: true), 256 * _kib);
      // Slower than the first window says, or the first bytes of a server
      // that has rested: it stays.
      expect(after(_mib, 220000), 256 * _kib);
      // Nothing over the round trip tells little: four times the bytes.
      expect(after(64 * _kib, 20000), 64 * _kib * 30000 ~/ 5000);
      expect(after(16 * _mib, 20000), pipelineMaxWindow);
      // No larger than what there is to move: 1 MiB goes in small parts.
      expect(after(256 * _kib, 21000, of: _mib), _mib);
      expect(after(32 * _kib, 21000, of: 100 * _kib), 256 * _kib);
      // Less than the round trip says that this one was too long.
      expect(after(_mib, 15000), 256 * _kib);
      expect(board.roundTrip, 15000);
      // With no round trip, or once the window has its size, nothing.
      board = LinkBoard(LinkBoard.allocate(4), clock: () => now)
        ..carried(_mib, 24000, of: 1 << 40, write: false);
      expect(board.window(write: false), 256 * _kib);
      board.quiet(20000);
      for (var i = 0; i < 3; i++) {
        now += 5000;
        final at = board.takeProbe()!;
        now += 60000;
        board
          ..active(0, write: false)
          ..echoed(at);
      }
      final found = board.window(write: false);
      board.carried(_mib, 24000, of: 1 << 40, write: false);
      expect(board.window(write: false), found);
    });

    test('does not double from a size that already fits the transfer', () {
      board
        ..quiet(20000)
        ..active(0, write: true)
        ..limited(write: true)
        ..carried(256 * _kib, 21000, of: _mib, write: true);
      now += 5000;
      final at = board.takeProbe()!;
      now += 20000;
      board
        ..active(0, write: true)
        ..echoed(at);
      expect(board.window(write: true), _mib);
    });

    test('takes no size from a round trip that others make longer', () {
      board.quiet(20000);
      // Traffic of others: the smallest window still waits 200 ms.
      for (var i = 0; i < 12; i++) {
        now += 5000;
        final at = board.takeProbe()!;
        now += 200000;
        board
          ..active(0, write: false)
          ..echoed(at);
      }
      expect(board.roundTrip, greaterThan(100000));
      final before = board.window(write: false);
      board.carried(32 * _kib, board.roundTrip, of: 1 << 40, write: false);
      expect(board.window(write: false), before);
    });

    test('forgets the link after a long pause of every line', () {
      board
        ..quiet(500)
        ..starting(0, write: false);
      now += 9000000;
      board.starting(1, write: false);
      expect(board.roundTrip, 500);
      now += 11000000;
      board.starting(0, write: false);
      expect(board.roundTrip, 0);
    });

    test('is used again once given back, as new', () {
      final a = LinkBoard.allocate(2);
      LinkBoard(a, clock: () => now).quiet(77);
      LinkBoard.giveBack(a);
      final b = LinkBoard.allocate(3);
      expect(b, a);
      expect(LinkBoard(b, clock: () => now).roundTrip, 0);
    });
  });

  test('a request is no larger than the server takes, a fixed window '
      'does not move', () {
    final board = LinkBoard(LinkBoard.allocate(1), clock: () => 5000000);
    expect(
      LaneWindow(board, 0, write: false, maxSize: 20 * _kib).room.part,
      20 * _kib,
    );
    expect(
      LaneWindow.fixed(_mib, 256 * _kib, write: true, maxSize: 64 * _kib).room,
      (window: _mib, part: 64 * _kib),
    );
    expect(LaneWindow.fixed(_kib, 256 * _kib, write: true).room, (
      window: 256 * _kib,
      part: 256 * _kib,
    ));
  });
}
