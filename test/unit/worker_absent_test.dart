// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// What the pool may send again, and the place of a worker that is still to
/// connect.
library;

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, package-internal
import 'package:dart_smb2/src/pool/handle.dart';
// ignore: implementation_imports, package-internal
import 'package:dart_smb2/src/pool/protocol.dart';
// ignore: implementation_imports, package-internal
import 'package:dart_smb2/src/pool/worker.dart';
import 'package:test/test.dart';

void main() {
  test('only what changes nothing may be cut short and sent again', () {
    const reads = <Request<Object?>>[
      ListDirectory('a'),
      ListDirectoryIds('a'),
      Stat('a'),
      StatVfs('a'),
      Readlink('a'),
      Echo(),
      ReadFile('a'),
      ReadRange('a', 0, 1),
      Open('a'),
      OpenRead('a', 0, 1),
      ReadHandle(1, 0, 1),
      ReadHandleInto(1, 0, 1),
    ];
    for (final r in reads) {
      expect(r.onlyReads, isTrue, reason: '${r.runtimeType}');
    }
    const others = <Request<Object?>>[
      WriteFile('a', 1),
      CreateFile('a', 1),
      WriteRange('a', 1, 0),
      Mkdir('a'),
      Rmdir('a'),
      DeleteFile('a'),
      Link('a', 'b'),
      Symlink('a', 'b', directory: false),
      Truncate('a', 1),
      SetFileTimes('a'),
      OpenCopy('a', 'b'),
      CopyChunks(1, 2, 0, 1),
      WriteHandle(1, 1, 0),
      FsyncHandle(1),
      FtruncateHandle(1, 1),
      CloseHandle(1),
      Close(),
    ];
    for (final r in others) {
      expect(r.onlyReads, isFalse, reason: '${r.runtimeType}');
    }
  });

  group('a slot whose worker is still to connect', () {
    test('has one that takes no request, and holds none', () async {
      final slot = Slot();
      final worker = slot.worker;
      expect(slot.joined, isFalse);
      expect(slot.load, 0);
      expect(slot.lostOnProbe, isNull);
      expect(worker.isDead, isTrue);
      expect(worker.isUsable, isFalse);
      expect(worker.inTransfer, isFalse);
      expect(worker.onlyReads, isTrue);
      expect(worker.cuts, 0);
      expect(worker.silentFor, Duration.zero);
      expect(worker.interrupted, isFalse);
      expect(worker.sendAgain(), isFalse);
      worker.post(const CloseHandle(1));
      await expectLater(
        worker.call(const Stat('a'), path: 'a'),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.type, 'type', Smb2ErrorType.connection)
              .having((e) => e.path, 'path', 'a'),
        ),
      );
      await worker.close();
      expect(worker.load, 0);
    });

    test('tells why its reconnect failed until it has a new one', () {
      const why = Smb2Exception('No route', type: Smb2ErrorType.connection);
      final slot = Slot();
      slot.lost = (slot.worker, why);
      expect(slot.lostOnProbe, same(why));
      slot.worker = Worker.absent();
      expect(slot.lostOnProbe, isNull);
    });
  });
}
