// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The wake-up channel of the pipelined workers, and the poll that waits
/// on it beside a socket.
library;

import 'dart:io';
import 'dart:isolate';

import 'package:dart_smb2/src/ffi/poll.dart';
import 'package:dart_smb2/src/ffi/wake.dart';
import 'package:test/test.dart';

bool woke(WakeChannel w, {int timeoutMs = 0}) =>
    pollSocketAndWake(-1, 0, w.readFd, WakeChannel.pollEvents, timeoutMs).woke;

void _makesOne(SendPort to) {
  _kept = WakeChannel.openWithOwner();
  to.send(_kept!.readFd);
}

/// Kept from the garbage collector until the isolate ends.
WakeChannel? _kept;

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

  test(
    'a poll cut short by the profiler is no failure',
    () async {
      // The VM's sampling profiler signals each thread about once a
      // millisecond, and poll() returns EINTR: a watch or a pipelined
      // worker that counted those as failures gave up in ~100 ms.
      final run = await Process.run(Platform.resolvedExecutable, [
        '--profiler',
        'test/_helpers/poll_under_profiler.dart',
      ]);
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      final m = RegExp(
        r'early (\d+) failed (\d+)',
      ).firstMatch(run.stdout as String);
      expect(m, isNotNull, reason: '${run.stdout}${run.stderr}');
      expect(int.parse(m![2]!), 0, reason: 'polls that said they failed');
      // The signals came (the Linux profiler sends them; macOS suspends
      // threads instead), so the check above saw them.
      if (Platform.isLinux) expect(int.parse(m[1]!), greaterThan(10));
    },
    skip: Platform.isWindows ? 'WSAPoll is not interrupted by signals' : null,
    timeout: const Timeout(Duration(seconds: 60)),
  );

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

  test('the end of the isolate that made it wakes the other side', () async {
    final ended = ReceivePort();
    final fd = ReceivePort();
    await Isolate.spawn(_makesOne, fd.sendPort, onExit: ended.sendPort);
    final readFd = await fd.first as int;
    await ended.first;
    final r = pollSocketAndWake(-1, 0, readFd, WakeChannel.pollEvents, 5000);
    expect(r.woke, isTrue);
    expect(WakeChannel.isAbandoned(readFd), isTrue);
    WakeChannel.closeAbandoned(readFd);
  });

  test('a channel in use is not abandoned', () {
    final other = WakeChannel.openWithOwner();
    expect(WakeChannel.isAbandoned(other.readFd), isFalse);
    other.signal();
    expect(WakeChannel.isAbandoned(other.readFd), isFalse);
    other.close();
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
