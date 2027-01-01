// The shape of smoke_test.dart without dart_smb2: short tests, isolates, a
// file and sockets, some seconds in all.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  Timer.periodic(const Duration(seconds: 5), (_) => print('ALIVE'));
  for (var n = 0; n < 9; n++) {
    testWidgets('control $n', (_) async {
      final r = await Future.wait([
        for (var i = 0; i < 4; i++)
          Isolate.run(() {
            var x = 0;
            for (var j = 0; j < 3000000; j++) {
              x = (x * 31 + j) & 0xffff;
            }
            return x;
          }),
      ]);
      expect(r.toSet().length, 1);
      final s = await Socket.connect('10.0.2.2', 445);
      s.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
  }
}
