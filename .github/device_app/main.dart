// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

// An app that makes the checks of test_app/integration_test/smoke_test.dart by
// itself, for the forks of Flutter that have no flutter test to run it: webOS,
// Tizen and tvOS. It talks to the server of SMB2_TEST_HOST, prints a line per
// check and ends with SMB2_APP_RESULT, on which headless_embedder leaves. The
// same lines go to smb2_app.txt in the temporary directory, for a system that
// keeps what an app prints.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/widgets.dart';

const _host = String.fromEnvironment('SMB2_TEST_HOST');
const _share = 'public';
const _user = String.fromEnvironment(
  'SMB2_TEST_USER',
  defaultValue: 'testuser',
);
const _pass = String.fromEnvironment(
  'SMB2_TEST_PASS',
  defaultValue: 'testpass',
);
const _seed = 'dart_smb2_seed.bin';
const _seedSize = 1024 * 1024;

int _passed = 0;
final File _log = File('${Directory.systemTemp.path}/smb2_app.txt');

void _say(String line) {
  print(line);
  _log.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
}

/// Runs [body] as the check [name]: an error or 60 seconds end the app's run.
Future<void> _check(String name, Future<void> Function() body) async {
  try {
    await body().timeout(const Duration(seconds: 60));
  } catch (e) {
    throw StateError('$name: $e');
  }
  _passed++;
  _say('SMB2_APP ok $name');
}

void _expect(Object? actual, Object? expected) {
  if (actual != expected) throw StateError('$actual instead of $expected');
}

Future<void> _failsWith(
  Future<void> Function() call,
  bool Function(Smb2Exception e) test,
) async {
  try {
    await call();
  } on Smb2Exception catch (e) {
    if (test(e)) return;
    rethrow;
  }
  throw StateError('no error');
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<Smb2Pool> _connect({
  required bool pipelined,
  String password = _pass,
  bool signing = false,
  bool seal = false,
}) => Smb2Pool.connect(
  host: _host,
  share: _share,
  user: _user,
  password: password,
  workers: 2,
  pipelined: pipelined,
  signing: signing,
  seal: seal,
  timeout: const Duration(seconds: 15),
);

Future<void> _offline() async {
  await _check('a connection refused is a network failure', () async {
    await _failsWith(
      () => Smb2Pool.connect(host: '127.0.0.1:1', share: 'x', workers: 2),
      (e) => e.isNetworkFailure,
    );
  });
}

/// The shares of the server. Samba on macOS loses the pipe of a listing now
/// and then: it passes the socket to its RPC service and closes its own copy
/// at once, and the kernel may shut a socket down while it is on the way. The
/// listing then fails with STATUS_PIPE_DISCONNECTED, and is made again.
Future<List<Smb2ShareInfo>> _listShares() async {
  for (var tries = 1; ; tries++) {
    try {
      return await Smb2Pool.listSharesOn(
        host: _host,
        user: _user,
        password: _pass,
      );
    } on Smb2Exception catch (e) {
      if (e.ntStatus != 0xC00000B0 || tries == 5) rethrow;
      _say('Listing $tries lost its pipe: $e');
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }
}

Future<void> _server({required bool pipelined}) async {
  final kind = 'pipelined: $pipelined,';
  final pool = await _connect(pipelined: pipelined);
  final dir = 'zz_app_${DateTime.now().microsecondsSinceEpoch}';
  await pool.mkdir(dir);

  await _check('$kind lists the shares and the share', () async {
    final shares = await _listShares();
    _expect(shares.any((s) => s.name == _share), true);
    final names = (await pool.listDirectory('')).map((e) => e.name);
    _expect(names.contains(_seed), true);
  });

  await _check('$kind reads, streams and downloads the seed', () async {
    _expect((await pool.stat(_seed)).size, _seedSize);
    final seed = await pool.readFile(_seed);
    _expect(seed.length, _seedSize);
    final streamed = BytesBuilder(copy: false);
    await for (final chunk in pool.streamFile(_seed, chunkSize: 256 << 10)) {
      streamed.add(chunk);
    }
    _expect(_same(streamed.takeBytes(), seed), true);
    final local = File('${Directory.systemTemp.path}/$dir.bin');
    _expect(await pool.downloadToFile(_seed, local.path), _seedSize);
    _expect(_same(local.readAsBytesSync(), seed), true);
    await pool.uploadFile(local.path, '$dir/up.bin');
    _expect(_same(await pool.readFile('$dir/up.bin'), seed), true);
    local.deleteSync();
    await pool.deleteFile('$dir/up.bin');
  });

  await _check('$kind writes, renames and deletes', () async {
    final data = Uint8List.fromList(List.generate(70000, (i) => i & 0xff));
    await pool.writeFile('$dir/a.bin', data);
    await pool.rename('$dir/a.bin', '$dir/b.bin');
    _expect(_same(await pool.readFile('$dir/b.bin'), data), true);
    await pool.streamWrite('$dir/c.bin', Stream.fromIterable([data, data]));
    _expect((await pool.stat('$dir/c.bin')).size, data.length * 2);
    await pool.deleteFile('$dir/b.bin');
    _expect(await pool.exists('$dir/b.bin'), false);
    await pool.deleteFile('$dir/c.bin');
  });

  await _check('$kind a time after 19 January 2038 stays', () async {
    final local = File('${Directory.systemTemp.path}/$dir.late')
      ..writeAsBytesSync([1, 2, 3]);
    final late = DateTime.utc(2040, 2, 3, 4, 5, 6);
    await pool.uploadFile(local.path, '$dir/late.bin', modified: late);
    _expect((await pool.stat('$dir/late.bin')).modified, late);
    final later = DateTime.utc(2050, 6, 7, 8, 9, 10);
    await pool.setFileTimes('$dir/late.bin', modified: later);
    _expect((await pool.stat('$dir/late.bin')).modified, later);
    local.deleteSync();
    await pool.deleteFile('$dir/late.bin');
  });

  await _check('$kind a cancel token ends a read', () async {
    // With the first of 16 chunks, so while the next ones are on their way.
    final token = Smb2CancelToken();
    await _failsWith(
      () => pool
          .streamFile(_seed, chunkSize: 64 << 10, cancelToken: token)
          .forEach((_) => token.cancel()),
      (e) => e.isCancelled,
    );
    _expect((await pool.stat(_seed)).size, _seedSize);
  });

  await _check('$kind a missing path is notFound', () async {
    await _failsWith(() => pool.stat('$dir/missing'), (e) => e.isNotFound);
  });

  await _check('$kind a wrong password is an authentication error', () async {
    await _failsWith(
      () => _connect(pipelined: pipelined, password: 'wrong'),
      (e) => e.isAuthError,
    );
  });

  for (final seal in [false, true]) {
    await _check('$kind 3 MiB ${seal ? 'encrypted' : 'signed'}', () async {
      final own = await _connect(
        pipelined: pipelined,
        signing: !seal,
        seal: seal,
      );
      final data = Uint8List.fromList(
        List.generate(3 << 20, (i) => i * 7 & 0xff),
      );
      await own.writeFile('$dir/d.bin', data);
      _expect(_same(await own.readFile('$dir/d.bin'), data), true);
      await own.deleteFile('$dir/d.bin');
      await own.disconnect();
    });
  }

  await pool.rmdir(dir);
  await pool.disconnect();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ColoredBox(color: Color(0xFF000000)));
  if (_log.existsSync()) _log.deleteSync();
  try {
    await _offline();
    await _server(pipelined: false);
    await _server(pipelined: true);
    _say('SMB2_APP_RESULT PASS ${Abi.current()} $_passed checks');
  } catch (e, s) {
    _say('SMB2_APP_RESULT FAIL $e\n$s');
  }
}
