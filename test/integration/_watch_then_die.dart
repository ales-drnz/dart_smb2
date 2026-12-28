// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// A program that ends by an error nobody caught while it watches a
/// directory: pool_hang_test.dart runs it, and times its end.
library;

import 'dart:async';
import 'dart:io';

import 'package:dart_smb2/dart_smb2.dart';

import '_fixture.dart';

Future<void> main(List<String> args) async {
  final dir = args.single;
  final pool = await connectPool(workers: 1);
  final started = Completer<void>();
  pool.watch(dir).listen((_) {
    if (!started.isCompleted) started.complete();
  });
  // The watch is on once it has told of a change.
  while (!started.isCompleted) {
    await pool.writeFile('$dir/ping', pattern(1));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  // Its isolate is back in its wait for the server.
  await Future<void>.delayed(const Duration(milliseconds: 500));
  stdout.writeln('dies');
  await stdout.flush();
  throw const Smb2Exception('Not caught', type: Smb2ErrorType.state);
}
