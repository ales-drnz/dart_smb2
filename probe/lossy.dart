// lossy.dart <host> <workers> <rounds>: readFile of 5 MiB after a rest of 300 ms, a line for each; with the steps of the window on stderr.
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';

Future<void> main(List<String> a) async {
  final p = await Smb2Pool.connect(host: a[0], share: 'public', user: 'testuser', password: 'testpass', workers: int.parse(a[1]), pipelined: true);
  final f = 'lossy$pid';
  await p.writeFile(f, Uint8List(5 << 20));
  for (var i = 0; i < int.parse(a[2]); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    stderr.writeln('READ $i');
    final sw = Stopwatch()..start();
    await p.readFile(f);
    stderr.writeln('READ $i took ${sw.elapsedMilliseconds}');
  }
  await p.deleteFile(f);
  await p.disconnect();
  exit(0);
}
