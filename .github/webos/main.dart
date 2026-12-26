// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

// The app of .github/scripts/webos_headless.sh: both kinds of pool against
// the server of SMB2_TEST_HOST, then a line with the result, which ends
// headless_embedder.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/widgets.dart';

const _host = String.fromEnvironment('SMB2_TEST_HOST');

Future<void> _drive({required bool pipelined}) async {
  final pool = await Smb2Pool.connect(
    host: _host,
    share: 'public',
    user: 'testuser',
    password: 'testpass',
    workers: 2,
    pipelined: pipelined,
    seal: true,
  );
  final dir = 'zz_webos_${DateTime.now().microsecondsSinceEpoch}';
  final data = Uint8List.fromList(List.generate(3 << 20, (i) => i * 7 & 0xff));
  await pool.mkdir(dir);
  await pool.writeFile('$dir/a.bin', data);
  final back = await pool.readFile('$dir/a.bin');
  var streamed = 0;
  await for (final chunk in pool.streamFile('$dir/a.bin')) {
    streamed += chunk.length;
  }
  final names = [for (final e in await pool.listDirectory(dir)) e.name];
  await pool.deleteFile('$dir/a.bin');
  await pool.rmdir(dir);
  await pool.disconnect();
  var same = back.length == data.length;
  for (var i = 0; same && i < data.length; i++) {
    same = back[i] == data[i];
  }
  if (!same || streamed != data.length || '$names' != '[a.bin]') {
    throw StateError('same: $same, streamed: $streamed, names: $names');
  }
  print('SMB2_WEBOS pipelined: $pipelined done');
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ColoredBox(color: Color(0xFF000000)));
  try {
    await _drive(pipelined: false);
    await _drive(pipelined: true);
    print('SMB2_WEBOS_RESULT PASS ${Abi.current()}');
  } catch (e, s) {
    print('SMB2_WEBOS_RESULT FAIL $e\n$s');
  }
}
