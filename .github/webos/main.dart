// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

// The app of .github/scripts/webos_headless.sh: the checks of
// test_app/integration_test/smoke_test.dart, which has no flutter test to run
// it on webOS, against the Samba of SMB2_TEST_HOST. It ends with a line that
// says how it went, on which headless_embedder leaves.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/widgets.dart';

const _host = String.fromEnvironment('SMB2_TEST_HOST');
const _share = 'public';
const _user = 'testuser';
const _pass = 'testpass';
const _seed = 'dart_smb2_seed.bin';
const _seedSize = 1024 * 1024;

int _passed = 0;

/// Runs [body] as the check [name]: an error or 60 seconds end the app's run.
Future<void> _check(String name, Future<void> Function() body) async {
  try {
    await body().timeout(const Duration(seconds: 60));
  } catch (e) {
    throw StateError('$name: $e');
  }
  _passed++;
  print('SMB2_WEBOS ok $name');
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

Future<void> _server({required bool pipelined}) async {
  final kind = 'pipelined: $pipelined,';
  final pool = await _connect(pipelined: pipelined);
  final dir = 'zz_webos_${DateTime.now().microsecondsSinceEpoch}';
  await pool.mkdir(dir);

  await _check('$kind lists the shares and the share', () async {
    final shares = await Smb2Pool.listSharesOn(
      host: _host,
      user: _user,
      password: _pass,
    );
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

  await _check('$kind a cancel token ends a read', () async {
    final token = Smb2CancelToken()..cancel();
    await _failsWith(
      () => pool.readFile(_seed, cancelToken: token),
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
  try {
    await _offline();
    await _server(pipelined: false);
    await _server(pipelined: true);
    print('SMB2_WEBOS_RESULT PASS ${Abi.current()} $_passed checks');
  } catch (e, s) {
    print('SMB2_WEBOS_RESULT FAIL $e\n$s');
  }
}
