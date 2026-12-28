// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

@Tags(['integration', 'any-mode'])
library;

import 'dart:io' show sleep;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:dart_smb2/src/ffi/wake.dart';
import 'package:test/test.dart';

import '_fixture.dart';

/// Makes a wake-up channel, and ends.
void _opensWake(SendPort to) {
  _wake = WakeChannel.openWithOwner();
  to.send(_wake!.readFd);
}

/// Kept from the garbage collector until the isolate ends.
WakeChannel? _wake;

void main() {
  final scratch = Scratch('client');
  late Smb2Client client;

  setUpAll(scratch.create);
  tearDownAll(scratch.delete);
  setUp(() => client = connectClient());
  tearDown(() => client.disconnect());

  group('connection', () {
    test('reports the negotiated request sizes', () {
      expect(client.isConnected, isTrue);
      expect(client.maxReadSize, greaterThan(0));
      expect(client.maxWriteSize, greaterThan(0));
    });

    test('disconnect is idempotent and later calls fail with state', () {
      client.disconnect();
      client.disconnect();
      expect(client.isConnected, isFalse);
      expect(
        () => client.stat(seedFile),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.type,
            'type',
            Smb2ErrorType.state,
          ),
        ),
      );
      client = connectClient();
    });

    test('a wrong password fails with auth and the NT status', () {
      expect(
        () => Smb2Client().connect(
          host: server.host,
          share: server.share,
          user: server.user,
          password: 'wrong',
        ),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.type, 'type', Smb2ErrorType.auth)
              .having((e) => e.ntStatus, 'ntStatus', 0xC000006D),
        ),
      );
    });

    test('a share that does not exist fails with notFound', () {
      expect(
        () => Smb2Client().connect(
          host: server.host,
          share: 'no_such_share',
          user: server.user,
          password: server.password,
        ),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNotFound,
            'isNotFound',
            isTrue,
          ),
        ),
      );
    });

    test('echo succeeds', () => client.echo());

    test('listShares lists the share without a connection', () {
      final shares = Smb2Client.listShares(
        host: server.host,
        user: server.user,
        password: server.password,
      );
      final share = shares.singleWhere((s) => s.name == server.share);
      expect(share.isDisk, isTrue);
      // Share names are case-insensitive: ksmbd lists this one as "ipc$".
      expect(
        shares.where((s) => s.name.toUpperCase() == r'IPC$').single.isHidden,
        isTrue,
      );
    });

    test('listShares signs, seals and pins the version when asked', () {
      for (final (seal, signing) in [(false, true), (true, false)]) {
        final shares = Smb2Client.listShares(
          host: server.host,
          user: server.user,
          password: server.password,
          seal: seal,
          signing: signing,
          version: Smb2Version.v311,
        );
        expect(shares.map((s) => s.name), contains(server.share));
      }
      // An anonymous session has no key to sign with: before the options
      // reached listShares it listed the shares unsigned all the same.
      expect(
        () => Smb2Client.listShares(host: server.host, signing: true),
        throwsType(Smb2ErrorType.accessDenied),
      );
      // SMB 2.1 has no encryption.
      expect(
        () => Smb2Client.listShares(
          host: server.host,
          user: server.user,
          password: server.password,
          seal: true,
          version: Smb2Version.v210,
        ),
        throwsType(Smb2ErrorType.accessDenied),
      );
    });
  });

  group('credentials', () {
    Smb2Client connectAs(
      String? user,
      String? password, {
      bool seal = false,
      bool signing = false,
      Smb2Version version = Smb2Version.any,
    }) => Smb2Client()
      ..connect(
        host: server.host,
        share: server.share,
        user: user,
        password: password,
        seal: seal,
        signing: signing,
        version: version,
      );

    void listsAndDisconnects(Smb2Client c) {
      try {
        expect(c.listDirectory('').map((e) => e.name), contains(seedFile));
      } finally {
        c.disconnect();
      }
    }

    test('a user with an empty password logs on as that user', () {
      listsAndDisconnects(connectAs(emptyPasswordUser, ''));
    });

    test('an empty password gives a session key to sign and seal with', () {
      listsAndDisconnects(connectAs(emptyPasswordUser, '', signing: true));
      listsAndDisconnects(
        connectAs(emptyPasswordUser, '', seal: true, version: Smb2Version.v311),
      );
    });

    test('an anonymous logon reaches a share that allows guests, on SMB '
        '3.1.1 too', () {
      // A guest session has no key, and libsmb2-r12 signed its
      // TREE_CONNECT on SMB 3.1.1 all the same: the server refused the
      // share with ACCESS_DENIED.
      for (final version in const [
        Smb2Version.v210,
        Smb2Version.v302,
        Smb2Version.v311,
        Smb2Version.any,
      ]) {
        final c = Smb2Client()
          ..connect(host: server.host, share: guestShare, version: version);
        listsAndDisconnects(c);
      }
      // Signing needs a key the guest session does not have.
      expect(
        () => Smb2Client().connect(
          host: server.host,
          share: guestShare,
          signing: true,
        ),
        throwsType(Smb2ErrorType.accessDenied),
      );
    }, skip: noGuest);

    test('a user the server maps to guest fails with accessDenied', () {
      // Samba's default maps an unknown user to guest. Nothing signs the
      // reply that says so, so after a password it is refused, as on
      // Windows: one on the path could forge it to turn signing off.
      for (final version in const [Smb2Version.v210, Smb2Version.v311]) {
        expect(
          () => Smb2Client().connect(
            host: server.host,
            share: guestShare,
            user: 'no-such-user',
            password: 'x',
            version: version,
          ),
          throwsA(
            isA<Smb2Exception>()
                .having((e) => e.type, 'type', Smb2ErrorType.accessDenied)
                .having((e) => e.message, 'message', contains('guest')),
          ),
        );
      }
    }, skip: noGuest);

    test('a user with a null password logs on anonymously', () {
      // The share refuses anonymous sessions at the tree connect.
      expect(
        () => connectAs(emptyPasswordUser, null),
        throwsType(Smb2ErrorType.accessDenied),
      );
    });

    test('a password without a user is not dropped for an anonymous logon', () {
      expect(
        () => Smb2Client().connect(
          host: server.host,
          share: guestShare,
          password: 'x',
        ),
        throwsType(Smb2ErrorType.accessDenied),
      );
    });

    test('an empty password for an account that has one fails with auth', () {
      expect(() => connectAs(server.user, ''), throwsType(Smb2ErrorType.auth));
    });

    test('no user with an empty password stays anonymous', () {
      expect(() => connectAs('', ''), throwsType(Smb2ErrorType.accessDenied));
      List<Smb2ShareInfo> list() =>
          Smb2Client.listShares(host: server.host, user: '', password: '');
      if (server.kind == ServerKind.samba) {
        // IPC$ takes anonymous sessions: a logon as user "" would be refused.
        expect(list().map((s) => s.name), contains(server.share));
      } else {
        // Not there; a logon as user "" would fail with auth.
        expect(list, throwsType(Smb2ErrorType.accessDenied));
      }
    });
  });

  group('reads', () {
    // The isolate that read them is gone by the time they are looked at.
    test('the bytes of a read leave their isolate whole', () async {
      final path = scratch.path('from_isolate');
      final data = pattern(1000);
      client.writeFile(path, data);
      for (var i = 0; i < 20; i++) {
        final (whole, range, part) = await _readElsewhere(path);
        expect(whole, data);
        expect(range, data.sublist(1));
        expect(part, data);
      }
    });

    test('readFile returns the whole seed', () {
      final data = client.readFile(seedFile);
      expect(data.length, seedSize);
      expect(data.every((b) => b == 0), isTrue);
    });

    test('a range larger than MaxReadSize comes back whole and in order', () {
      final size = client.maxReadSize * 2 + 12345;
      final data = pattern(size);
      final path = scratch.path('big.bin');
      client.writeFile(path, data);
      final range = client.readFileRange(path, offset: 7, length: size - 7);
      expect(sameBytes(range, data.sublist(7)), isTrue);
      expect(sameBytes(client.readFile(path), data), isTrue);
    });

    test(
      'readFileChunked with chunks larger than MaxReadSize keeps every byte',
      () {
        final size = client.maxReadSize * 2 + 999;
        final data = pattern(size);
        final path = scratch.path('chunked.bin');
        client.writeFile(path, data);
        final chunks = client
            .readFileChunked(path, chunkSize: client.maxReadSize + 4096)
            .toList();
        expect(chunks.fold<int>(0, (n, c) => n + c.length), size);
        expect(sameBytes([for (final c in chunks) ...c], data), isTrue);
      },
    );

    test(
      'readFileChunked left halfway keeps its file until disconnect',
      () async {
        final path = scratch.path('left_halfway.bin');
        client.writeFile(path, pattern(10000));
        final c = connectClient();
        for (final chunk in c.readFileChunked(path, chunkSize: 1000)) {
          expect(chunk, pattern(10000).sublist(0, 1000));
          break;
        }
        expect(await openCountOn(path), 1);
        expect(c.readFile(path), pattern(10000));
        c.disconnect();
        await eventually(() async => await openCountOn(path) == 0);
      },
      tags: 'samba-only',
    );

    test('a range past the end returns the bytes there are', () {
      expect(
        client
            .readFileRange(seedFile, offset: seedSize - 10, length: 100)
            .length,
        10,
      );
      expect(
        client.readFileRange(seedFile, offset: seedSize, length: 100),
        isEmpty,
      );
      expect(client.readFileRange(seedFile, length: 0), isEmpty);
    });

    test('negative offsets and lengths fail with invalidParam', () {
      final invalid = throwsA(
        isA<Smb2Exception>().having(
          (e) => e.type,
          'type',
          Smb2ErrorType.invalidParam,
        ),
      );
      expect(
        () => client.readFileRange(seedFile, offset: -1, length: 1),
        invalid,
      );
      expect(() => client.readFileRange(seedFile, length: -1), invalid);
      expect(() => client.truncate(scratch.path('x'), -1), invalid);
    });

    test('a missing path fails with notFound and exists says false', () {
      expect(
        () => client.stat('no/such/file'),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNotFound,
            'isNotFound',
            isTrue,
          ),
        ),
      );
      expect(client.exists('no_such_file'), isFalse);
      expect(client.exists(seedFile), isTrue);
    });

    test('leading slashes and backslashes name the same path', () {
      expect(client.stat('/$seedFile').size, seedSize);
      client.writeFile(scratch.path('slash.bin'), Uint8List(3));
      expect(client.stat('\\${scratch.dir}\\slash.bin').size, 3);
    });

    test(
      'a NUL in a path fails with invalidParam before reaching the server',
      () {
        for (final call in <void Function()>[
          () => client.stat('a\u0000b'),
          () => client.writeFile('a\u0000b', Uint8List(1)),
          () => client.mkdir('a\u0000b'),
          () => client.rename(seedFile, 'a\u0000b'),
          () => client.setFileTimes('a\u0000b', modified: DateTime.now()),
        ]) {
          expect(
            call,
            throwsA(
              isA<Smb2Exception>().having(
                (e) => e.type,
                'type',
                Smb2ErrorType.invalidParam,
              ),
            ),
          );
        }
      },
    );

    test('stat and listDirectory agree, with sub-second times', () {
      final path = scratch.path('times.bin');
      client.writeFile(path, Uint8List(5));
      final when = DateTime.utc(2024, 5, 6, 7, 8, 9, 123, 456);
      client.setFileTimes(path, modified: when);
      final st = client.stat(path);
      expect(st.modified, when);
      final entry = client
          .listDirectory(scratch.dir)
          .singleWhere((e) => e.name == 'times.bin');
      expect(entry.stat, st);
      expect(entry.isFile, isTrue);
    });

    test('statvfs reports plausible totals', () {
      final vfs = client.statvfs('');
      expect(vfs.totalSize, greaterThan(0));
      expect(vfs.freeSize, lessThanOrEqualTo(vfs.totalSize));
    });

    test('readlink of a regular file fails', () {
      expect(() => client.readlink(seedFile), throwsA(isA<Smb2Exception>()));
    });
  });

  group('handles', () {
    test('openFileWithSize + readFromHandle round-trip', () {
      final (h, size) = client.openFileWithSize(seedFile);
      expect(size, seedSize);
      expect(client.readFromHandle(h, offset: 100, length: 50).length, 50);
      client.closeHandle(h);
      expect(h.isClosed, isTrue);
    });

    test('closing twice does nothing, any other use fails with state', () {
      final h = client.openFile(seedFile);
      client.closeHandle(h);
      client.closeHandle(h);
      final state = throwsA(
        isA<Smb2Exception>().having((e) => e.type, 'type', Smb2ErrorType.state),
      );
      expect(() => client.readFromHandle(h, length: 1), state);
      expect(() => client.fsyncHandle(h), state);
    });

    test('a handle of another client is refused', () {
      final other = connectClient();
      try {
        final h = other.openFile(seedFile);
        expect(
          () => client.readFromHandle(h, length: 1),
          throwsA(
            isA<Smb2Exception>().having(
              (e) => e.type,
              'type',
              Smb2ErrorType.state,
            ),
          ),
        );
        expect(() => client.closeHandle(h), throwsA(isA<Smb2Exception>()));
        other.closeHandle(h);
      } finally {
        other.disconnect();
      }
    });

    test('disconnect closes the open handles', () {
      final h = client.openFile(seedFile);
      client.disconnect();
      expect(h.isClosed, isTrue);
      client = connectClient();
    });

    test('write handle: write, fsync, ftruncate, read back', () {
      final path = scratch.path('handle.bin');
      final h = client.openFileWrite(path, truncate: true);
      client.writeToHandle(h, Uint8List.fromList([1, 2, 3, 4]));
      client.writeToHandle(h, Uint8List.fromList([9]), offset: 6);
      client.fsyncHandle(h);
      client.closeHandle(h);
      expect(client.readFile(path), [1, 2, 3, 4, 0, 0, 9]);
      final t = client.openFileWrite(path);
      client.ftruncateHandle(t, 2);
      client.closeHandle(t);
      expect(client.readFile(path), [1, 2]);
    });
  });

  group('errors', () {
    Matcher failsWith(Smb2ErrorType type) =>
        throwsA(isA<Smb2Exception>().having((e) => e.type, 'type', type));

    test('an earlier status does not classify a later failure', () {
      final src = scratch.path('stale_src');
      final dst = scratch.path('stale_dst');
      client
        ..writeFile(src, Uint8List(1))
        ..writeFile(dst, Uint8List(1));
      // Leaves OBJECT_NAME_NOT_FOUND in the context and its message.
      expect(
        () => client.readFile('no_such_file'),
        failsWith(Smb2ErrorType.notFound),
      );
      expect(
        () => client.rename(src, dst),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.type, 'type', Smb2ErrorType.alreadyExists)
              .having((e) => e.ntStatus, 'ntStatus', isNot(0xC0000034))
              .having(
                (e) => e.message,
                'message',
                isNot(contains('0xc0000034')),
              ),
        ),
      );
    });

    test('an open or a listing reports the errno of its status', () {
      expect(
        () => client.readFile('no_such_file'),
        throwsA(
          isA<Smb2Exception>()
              .having((e) => e.ntStatus, 'ntStatus', 0xC0000034)
              .having((e) => e.errno, 'errno', isNotNull),
        ),
      );
      expect(
        () => client.listDirectory('no_such_dir'),
        throwsA(
          isA<Smb2Exception>().having((e) => e.errno, 'errno', isNotNull),
        ),
      );
    });

    test('an unknown user fails with auth, or accessDenied as a guest', () {
      // Samba's default maps unknown users to guest, which the logon
      // refuses after a password.
      expect(
        () => Smb2Client().connect(
          host: server.host,
          share: server.share,
          user: 'no_such_user',
          password: 'x',
        ),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.type,
            'type',
            anyOf(Smb2ErrorType.auth, Smb2ErrorType.accessDenied),
          ),
        ),
      );
    });

    test('a read too large to allocate fails with invalidParam', () {
      final handle = client.openFile(seedFile);
      try {
        expect(
          () => client.readFromHandle(handle, length: 1 << 62),
          failsWith(Smb2ErrorType.invalidParam),
        );
      } finally {
        client.closeHandle(handle);
      }
    });

    test('a range longer than the file reads to its end', () {
      expect(
        client.readFileRange(seedFile, offset: 10, length: 1 << 62),
        hasLength(seedSize - 10),
      );
      expect(
        client.readFileRange(seedFile, offset: seedSize + 5, length: 10),
        isEmpty,
      );
    });

    test('truncate on a directory fails and keeps it', () {
      final dir = scratch.path('not_truncated');
      client.mkdir(dir);
      expect(
        () => client.truncate(dir, 0),
        failsWith(Smb2ErrorType.isADirectory),
      );
      client.rmdir(dir);
    });

    test('a host name that does not resolve is a network failure', () {
      expect(
        () => Smb2Client().connect(
          host: 'no-such-host.invalid',
          share: server.share,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNetworkFailure,
            'isNetworkFailure',
            isTrue,
          ),
        ),
      );
    });

    test('deleteFile on a directory fails and keeps it', () {
      final dir = scratch.path('not_a_file');
      client
        ..mkdir(dir)
        ..writeFile('$dir/f', Uint8List(1));
      expect(
        () => client.deleteFile(dir),
        failsWith(Smb2ErrorType.isADirectory),
      );
      expect(client.exists('$dir/f'), isTrue);
      client.deleteFile('$dir/f');
      expect(
        () => client.deleteFile(dir),
        failsWith(Smb2ErrorType.isADirectory),
      );
      client.rmdir(dir);
    });
  });

  group('writes and management', () {
    test(
      'writeFile replaces, writeFileRange patches, writeFileChunked streams',
      () {
        final path = scratch.path('w.bin');
        client.writeFile(path, Uint8List.fromList([1, 2, 3, 4, 5]));
        client.writeFile(path, Uint8List.fromList([7, 7]));
        expect(client.readFile(path), [7, 7]);
        client.writeFileRange(path, Uint8List.fromList([5]), offset: 3);
        expect(client.readFile(path), [7, 7, 0, 5]);
        client.writeFileChunked(path, [
          Uint8List.fromList([1]),
          Uint8List.fromList([2, 3]),
        ]);
        expect(client.readFile(path), [1, 2, 3]);
      },
    );

    test('a write larger than MaxWriteSize lands whole', () {
      final data = pattern(client.maxWriteSize * 2 + 77);
      final path = scratch.path('bigwrite.bin');
      client.writeFile(path, data);
      expect(sameBytes(client.readFile(path), data), isTrue);
    });

    test('mkdir, rename, rmdir, deleteFile and their typed failures', () {
      final dir = scratch.path('d');
      client.mkdir(dir);
      expect(
        () => client.mkdir(dir),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.type,
            'type',
            Smb2ErrorType.alreadyExists,
          ),
        ),
      );
      client.writeFile('$dir/f', Uint8List(1));
      expect(
        () => client.rmdir(dir),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.type,
            'type',
            Smb2ErrorType.notEmpty,
          ),
        ),
      );
      client.rename('$dir/f', '$dir/g');
      expect(client.exists('$dir/f'), isFalse);
      client.deleteFile('$dir/g');
      expect(
        () => client.deleteFile('$dir/g'),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNotFound,
            'isNotFound',
            isTrue,
          ),
        ),
      );
      client.rmdir(dir);
      expect(client.exists(dir), isFalse);
      expect(
        () => client.rmdir(dir),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNotFound,
            'isNotFound',
            isTrue,
          ),
        ),
      );
    });

    test('truncate shrinks and extends', () {
      final path = scratch.path('t.bin');
      client.writeFile(path, Uint8List(10));
      client.truncate(path, 4);
      expect(client.fileSize(path), 4);
      client.truncate(path, 8);
      expect(client.fileSize(path), 8);
    });

    test('setFileTimes validates its arguments and works on directories', () {
      final invalid = throwsA(
        isA<Smb2Exception>().having(
          (e) => e.type,
          'type',
          Smb2ErrorType.invalidParam,
        ),
      );
      expect(() => client.setFileTimes(seedFile), invalid);
      expect(
        () => client.setFileTimes(seedFile, modified: DateTime.utc(1960)),
        invalid,
      );
      final when = DateTime.utc(2020, 1, 2, 3, 4, 5);
      client.setFileTimes(scratch.dir, modified: when, accessed: when);
      expect(client.stat(scratch.dir).modified, when);
      expect(
        () => client.setFileTimes('no_such', modified: when),
        throwsA(
          isA<Smb2Exception>().having(
            (e) => e.isNotFound,
            'isNotFound',
            isTrue,
          ),
        ),
      );
    });

    test('the client replaces an existing file only when asked', () {
      final a = scratch.path('rn_a'), b = scratch.path('rn_b');
      client
        ..writeFile(a, pattern(10))
        ..writeFile(b, pattern(20));
      expect(
        () => client.rename(a, b),
        throwsType(Smb2ErrorType.alreadyExists),
      );
      client.rename(a, b, overwrite: true);
      expect(client.exists(a), isFalse);
      expect(client.readFile(b), pattern(10));
    });
  });

  group('watch', () {
    test('an abandoned wait makes no more of what the server says', () async {
      final dir = scratch.path('cw_abandoned');
      client.mkdir(dir);
      final w = client.watch(dir);
      final ended = ReceivePort();
      final fd = ReceivePort();
      await Isolate.spawn(_opensWake, fd.sendPort, onExit: ended.sendPort);
      final readFd = await fd.first as int;
      await ended.first;
      final other = connectClient();
      try {
        other.writeFile('$dir/a', pattern(3));
        // The notification has come in: both are readable.
        sleep(const Duration(milliseconds: 500));
        const wait = Duration(seconds: 5);
        expect(w.nextOrWake(timeout: wait, wakeFd: readFd), isEmpty);
        expect(w.next(timeout: wait), isNotEmpty);
      } finally {
        WakeChannel.closeAbandoned(readFd);
        w.close();
        other
          ..deleteFile('$dir/a')
          ..rmdir(dir)
          ..disconnect();
      }
    }, skip: noWatch);

    test('a watched directory renamed stays watched under its old path', () {
      // The watch opens it sharing delete.
      final dir = scratch.path('cw_moved');
      final moved = scratch.path('cw_moved2');
      client.mkdir(dir);
      final w = client.watch(dir);
      final other = connectClient();
      try {
        other
          ..rename(dir, moved)
          ..writeFile('$moved/a', pattern(3));
        final got = <Smb2ChangeEvent>[];
        final clock = Stopwatch()..start();
        while (!got.any((e) => e.action == Smb2ChangeAction.added) &&
            clock.elapsed < const Duration(seconds: 10)) {
          got.addAll(w.next(timeout: const Duration(seconds: 1)));
        }
        expect(
          got,
          contains(Smb2ChangeEvent(Smb2ChangeAction.added, '$dir/a')),
        );
      } finally {
        w.close();
        other
          ..deleteFile('$moved/a')
          ..rmdir(moved)
          ..disconnect();
      }
    }, skip: noWatch);

    test('a watched directory deleted ends the watch with notFound', () {
      final dir = scratch.path('cw_gone');
      client.mkdir(dir);
      final w = client.watch(dir);
      final other = connectClient();
      try {
        other.rmdir(dir);
        expect(() {
          final clock = Stopwatch()..start();
          while (clock.elapsed < const Duration(seconds: 10)) {
            w.next(timeout: const Duration(seconds: 1));
          }
        }, throwsType(Smb2ErrorType.notFound));
        expect(other.exists(dir), isFalse);
      } finally {
        w.close();
        other.disconnect();
      }
    }, skip: noWatch);

    test('reports creates, renames and deletes in order', () {
      final dir = scratch.path('cw');
      client.mkdir(dir);
      final w = client.watch(dir);
      try {
        expect(w.next(timeout: const Duration(milliseconds: 200)), isEmpty);
        final other = connectClient();
        try {
          other
            ..writeFile('$dir/a', pattern(3))
            ..rename('$dir/a', '$dir/b')
            ..deleteFile('$dir/b');
        } finally {
          other.disconnect();
        }
        final got = <Smb2ChangeEvent>[];
        final clock = Stopwatch()..start();
        while (!got.any((e) => e.action == Smb2ChangeAction.removed) &&
            clock.elapsed < const Duration(seconds: 10)) {
          got.addAll(w.next(timeout: const Duration(seconds: 1)));
        }
        expect(
          got,
          containsAllInOrder([
            Smb2ChangeEvent(Smb2ChangeAction.added, '$dir/a'),
            Smb2ChangeEvent(Smb2ChangeAction.renamedFrom, '$dir/a'),
            Smb2ChangeEvent(Smb2ChangeAction.renamedTo, '$dir/b'),
            Smb2ChangeEvent(Smb2ChangeAction.removed, '$dir/b'),
          ]),
        );
      } finally {
        w.close();
      }
      expect(w.isClosed, isTrue);
      expect(w.next, throwsType(Smb2ErrorType.state));
      // The directory is free again.
      client.rmdir(dir);
    }, skip: noWatch);

    test('keeps changes made while other calls run', () {
      final dir = scratch.path('cw_busy');
      client.mkdir(dir);
      final w = client.watch(dir);
      try {
        // Samba may report the write before the create, in a batch of its
        // own: the create is looked for in every batch, not in the first.
        // It may also start to watch a moment after it was asked to, and
        // miss a file made at once: another one follows.
        const added = Smb2ChangeAction.added;
        final got = <Smb2ChangeEvent>[];
        for (var i = 0; i < 10 && !got.any((e) => e.action == added); i++) {
          client.writeFile('$dir/x$i', pattern(1));
          // The reply may arrive during these calls; it is kept.
          client
            ..stat('$dir/x$i')
            ..listDirectory(dir);
          got.addAll(w.next(timeout: const Duration(seconds: 1)));
        }
        expect(
          got.where((e) => e.action == added).map((e) => e.path),
          contains(startsWith('$dir/x')),
        );
      } finally {
        w.close();
      }
    }, skip: noWatch);

    test('recursive watches report paths below the directory', () {
      final dir = scratch.path('cw_tree');
      client
        ..mkdir(dir)
        ..mkdir('$dir/sub');
      final w = client.watch(dir, recursive: true);
      try {
        client.writeFile('$dir/sub/deep', pattern(1));
        final got = <Smb2ChangeEvent>[];
        final clock = Stopwatch()..start();
        while (!got.any((e) => e.path == '$dir/sub/deep') &&
            clock.elapsed < const Duration(seconds: 10)) {
          got.addAll(w.next(timeout: const Duration(seconds: 1)));
        }
        expect(got.map((e) => e.path), contains('$dir/sub/deep'));
      } finally {
        w.close();
      }
    }, skip: noWatch);

    test('a file or a missing path cannot be watched', () {
      client.writeFile(scratch.path('cw_file'), pattern(1));
      expect(
        () => client.watch(scratch.path('cw_file')),
        throwsType(Smb2ErrorType.notADirectory),
      );
      expect(
        () => client.watch(scratch.path('cw_missing')),
        throwsType(Smb2ErrorType.notFound),
      );
      expect(
        () => client.watch(scratch.dir, filter: 0),
        throwsType(Smb2ErrorType.invalidParam),
      );
    });

    test('a zero timeout still reads what has arrived', () {
      final dir = scratch.path('cw_zero');
      client.mkdir(dir);
      final w = client.watch(dir);
      try {
        expect(w.next(timeout: Duration.zero), isEmpty);
        final other = connectClient();
        try {
          other.writeFile('$dir/z', pattern(1));
        } finally {
          other.disconnect();
        }
        final got = <Smb2ChangeEvent>[];
        final clock = Stopwatch()..start();
        while (got.isEmpty && clock.elapsed < const Duration(seconds: 10)) {
          sleep(const Duration(milliseconds: 100));
          got.addAll(w.next(timeout: Duration.zero));
        }
        expect(got.first, Smb2ChangeEvent(Smb2ChangeAction.added, '$dir/z'));
      } finally {
        w.close();
      }
    }, skip: noWatch);

    test('an isolate that ends without disconnect() does not crash', () async {
      // The context of a client that watched holds a request whose
      // callback is Dart code: freeing it as the isolate goes would call
      // it, and abort the VM.
      final left = ReceivePort();
      // The share root: their connections stay until the process ends,
      // and the root is never removed.
      await Isolate.spawn(_watchAndLeave, '', onExit: left.sendPort);
      await left.first;
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(_watchAndStay, (ready.sendPort, ''));
      await ready.first;
      final exited = ReceivePort();
      isolate
        ..addOnExitListener(exited.sendPort)
        ..kill(priority: Isolate.immediate);
      await exited.first;
      // Still here: collect what the isolates left.
      for (var i = 0; i < 64; i++) {
        Uint8List(1024 * 1024);
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });

    test('disconnect closes the watchers', () {
      final c = connectClient();
      final w = c.watch(scratch.dir);
      c.disconnect();
      expect(w.isClosed, isTrue);
    });
  });
}

/// Watches [dir] and returns, leaving the client connected.
void _watchAndLeave(String dir) => connectClient().watch(dir);

/// Watches a directory and stays, until it is killed.
Future<void> _watchAndStay((SendPort, String) init) async {
  final c = connectClient()..watch(init.$2);
  init.$1.send(null);
  await Future<void>.delayed(const Duration(minutes: 1));
  c.disconnect();
}

/// The 1000 bytes of [path], all but the first, and all again through a
/// handle, read in an isolate that ends with them.
Future<(Uint8List, Uint8List, Uint8List)> _readElsewhere(String path) =>
    Isolate.run(() {
      final c = connectClient();
      try {
        final handle = c.openFile(path);
        final part = c.readFromHandle(handle, length: 1000);
        c.closeHandle(handle);
        return (
          c.readFile(path),
          c.readFileRange(path, offset: 1, length: 999),
          part,
        );
      } finally {
        c.disconnect();
      }
    });
