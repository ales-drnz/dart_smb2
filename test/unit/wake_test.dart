// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The wake-up channel of the pipelined workers, and the poll that waits
/// on it beside a socket.
library;

import 'package:dart_smb2/src/ffi/poll.dart';
import 'package:dart_smb2/src/ffi/wake.dart';
import 'package:test/test.dart';

bool woke(WakeChannel w, {int timeoutMs = 0}) =>
    pollSocketAndWake(-1, 0, w.readFd, WakeChannel.pollEvents, timeoutMs).woke;

void main() {
  late WakeChannel wake;
  setUp(() => wake = WakeChannel.open());
  tearDown(() => wake.close());

  test('a signal wakes the poll, and a drain quiets it', () {
    expect(woke(wake), isFalse);
    wake.signal();
    expect(woke(wake), isTrue);
    // Not drained: still readable.
    expect(woke(wake), isTrue);
    WakeChannel.drain(wake.readFd);
    expect(woke(wake), isFalse);
  });

  test('tokens are read back whole and in order', () {
    expect(WakeChannel.readTokens(wake.readFd), isEmpty);
    // More than one read's worth, the largest one included.
    final sent = [for (var i = 1; i <= 100; i++) i * 1000003, -1 >>> 1];
    sent.forEach(wake.signalToken);
    expect(WakeChannel.readTokens(wake.readFd), sent);
    expect(woke(wake), isFalse);
  });

  test('a poll without a signal waits out its timeout', () {
    final clock = Stopwatch()..start();
    final r = pollSocketAndWake(-1, 0, wake.readFd, WakeChannel.pollEvents, 50);
    expect(r.woke, isFalse);
    expect(r.failed, isFalse);
    expect(r.revents, 0);
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(40));
  });

  test('a full channel drops signals instead of blocking', () {
    for (var i = 0; i < 200000; i++) {
      wake.signal();
    }
    expect(woke(wake), isTrue);
    WakeChannel.drain(wake.readFd);
    expect(woke(wake), isFalse);
  });

  test('signals after close are dropped, and close is idempotent', () {
    final other = WakeChannel.open()..close();
    other
      ..signal()
      ..close();
  });

  test('channels are told apart', () {
    final other = WakeChannel.open();
    try {
      other.signal();
      expect(woke(wake), isFalse);
      expect(woke(other), isTrue);
    } finally {
      other.close();
    }
  });
}
