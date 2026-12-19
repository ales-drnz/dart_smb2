// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Run by `test/unit/wake_test.dart` under `dart --profiler`: polls an
/// empty wake-up channel for about a second, with [pollSocketAndWake] and
/// with [pollSocket], and prints how many polls ended before their time
/// (the profiler's signals cut them short) and how many said they failed.
library;

import 'package:dart_smb2/src/ffi/poll.dart';
import 'package:dart_smb2/src/ffi/wake.dart';

void main() {
  final wake = WakeChannel.open();
  var early = 0;
  var failed = 0;
  final clock = Stopwatch()..start();
  for (var round = 0; round < 2; round++) {
    final end = clock.elapsedMilliseconds + 500;
    while (clock.elapsedMilliseconds < end) {
      final left = end - clock.elapsedMilliseconds;
      if (round == 0) {
        final polled = pollSocketAndWake(
          -1,
          0,
          wake.readFd,
          WakeChannel.pollEvents,
          left,
        );
        if (polled.failed) failed++;
      } else if (pollSocket(wake.readFd, WakeChannel.pollEvents, left) < 0) {
        failed++;
      }
      if (clock.elapsedMilliseconds < end - 1) early++;
    }
  }
  wake.close();
  print('early $early failed $failed');
}
