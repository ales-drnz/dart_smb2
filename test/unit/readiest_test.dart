// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Which idle connection of a pipelined pool the next call goes to.
library;

// ignore: implementation_imports, the choice is package-internal
import 'package:dart_smb2/src/pool/worker.dart';
import 'package:test/test.dart';

void main() {
  WorkSpan span(int from, int to) => (
    from: DateTime.fromMillisecondsSinceEpoch(from),
    to: DateTime.fromMillisecondsSinceEpoch(to),
  );

  test('the one used last, after calls one after the other', () {
    expect(readiest([span(0, 20), span(20, 40), span(40, 60)]), 2);
    expect(readiest([span(40, 60), span(0, 20), span(20, 40)]), 0);
    expect(readiest([span(0, 20)]), 0);
  });

  test('the first to end of those that shared a burst', () {
    expect(readiest([span(100, 183), span(100, 159), span(100, 177)]), 1);
    // One that rested meanwhile is no part of it.
    expect(readiest([span(100, 183), span(100, 159), span(0, 90)]), 1);
  });

  test('not one that has rested since', () {
    expect(readiest([span(0, 10000), span(0, 6000)]), 0);
  });

  test('not one with a short call next to a long one', () {
    expect(readiest([span(0, 900), span(300, 320)]), 0);
  });
}
