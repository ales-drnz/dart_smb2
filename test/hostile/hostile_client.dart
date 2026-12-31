// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// One client run against the hostile fake server, in a process of its own:
/// hostile_test.dart builds and starts it, so a crash or a hang of the VM is an
/// outcome the test can see instead of the end of the test run.
///
///     dart run test/hostile/hostile_client.dart <port> <op>
///
/// Prints one line of JSON: `{"result": ...}` or `{"error": {type,
/// message, ntStatus, errno}}`, then `done`.
///
/// The ops starting with `p` (`pread`, `pwrite`, `pstat`, `pecho`, `plist`, `popen`,
/// `preadfile`, `prange`, `pstream`, `pwith`, `pcompounds`, `pdelete`,
/// `psealed`) go through a pool of one pipelined worker, which reads and writes handles, lists, opens, closes, reads small
/// files and stats with libsmb2's async calls. The same op with a `y` in
/// place of the `p` goes through a pool of one sync worker.
///
/// A dialect after the op (`sealed:v302`) is the only one the client offers,
/// where the server would pick SMB 2.1.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:dart_smb2/src/smb2_client.dart' show debugFileCompounds;

Future<void> main(List<String> args) async {
  final host = '127.0.0.1:${args[0]}';
  final [op, ...version] = args[1].split(':');
  final dialect = version.isEmpty
      ? Smb2Version.any
      : Smb2Version.values.byName(version.single);
  const timeout = Duration(seconds: 2);
  Object? result;
  Map<String, Object?>? error;
  try {
    if (op.startsWith('p') || op.startsWith('y')) {
      result = await _pipelined(host, op, timeout, dialect);
    } else if (op == 'shares') {
      final shares = Smb2Client.listShares(
        host: host,
        user: 'testuser',
        password: 'testpass',
        timeout: timeout,
      );
      result = [
        for (final s in shares) [s.name.length, s.remark.length],
      ];
    } else {
      final client = Smb2Client()
        ..connect(
          host: host,
          share: 'public',
          user: 'testuser',
          password: 'testpass',
          timeout: timeout,
          seal: op == 'sealed',
          version: dialect,
        );
      switch (op) {
        case 'sealed':
          result = 'ok';
        case 'echo':
          client.echo();
          result = 'ok';
        case 'list':
          final entries = client.listDirectory('dir');
          result = [for (final e in entries.take(20)) e.name.length];
        case 'stat':
          final s = client.stat('dir/file.bin');
          result = [s.size, s.modified.millisecondsSinceEpoch];
        case 'readlink':
          result = client.readlink('dir/link').length;
        case 'read':
          // Handle reads of the harness sizes: 1, 100, 4096 bytes.
          final h = client.openFile('dir/file.bin');
          final sizes = <int>[];
          try {
            for (final n in [1, 100, 4096]) {
              final Uint8List data = client.readFromHandle(h, length: n);
              sizes.add(data.length);
              // Touch every byte the call says it returned.
              var x = 0;
              for (final b in data) {
                x ^= b;
              }
              sizes.add(x & 0);
            }
          } finally {
            client.closeHandle(h);
          }
          result = sizes;
        case 'write':
          final h = client.openFileWrite('dir/file.bin');
          try {
            for (final n in [1, 4096, 70000]) {
              client.writeToHandle(h, Uint8List(n)..fillRange(0, n, 0x41));
            }
          } finally {
            client.closeHandle(h);
          }
          result = 'ok';
        case 'rangecompounds':
          // The bytes, and the reads that went with their open.
          final n = client.readFileRange('dir/file.bin', length: 200000).length;
          result = [n, debugFileCompounds];
        case 'readfile':
          result = client.readFile('dir/file.bin').length;
        case 'readbytes':
          final bytes = client.readFile('dir/file.bin');
          result = [bytes.length, ...bytes.toSet()];
        case 'rangebytes':
          final bytes = client.readFileRange('dir/file.bin', length: 200000);
          result = [bytes.length, ...bytes.toSet()];
        case 'writefile':
          client.writeFile('dir/file.bin', Uint8List(3 << 20));
          result = 'ok';
        case 'writechunked':
          client.writeFileChunked('dir/file.bin', [Uint8List(70000)]);
          result = 'ok';
        case 'readrange':
          result = client.readFileRange('dir/file.bin', length: 200000).length;
        case 'delete':
          client.deleteFile('dir/here.bin');
          result = 'ok';
        case 'watch':
          final w = client.watch('dir');
          try {
            result = w.next(timeout: const Duration(seconds: 2)).length;
          } finally {
            w.close();
          }
        default:
          throw ArgumentError(op);
      }
      client.disconnect();
    }
  } on Smb2Exception catch (e) {
    error = {
      'type': e.type.name,
      'message': e.message,
      'ntStatus': e.ntStatus,
      'errno': e.errno,
    };
  }
  stdout.writeln(
    jsonEncode(error == null ? {'result': result} : {'error': error}),
  );
  stdout.writeln('done');
}

/// [op] through a pool of one worker.
Future<Object?> _pipelined(
  String host,
  String op,
  Duration timeout,
  Smb2Version dialect,
) async {
  final pool = await Smb2Pool.connect(
    host: host,
    share: 'public',
    user: 'testuser',
    password: 'testpass',
    timeout: timeout,
    workers: 1,
    pipelined: op.startsWith('p'),
    seal: op.endsWith('sealed'),
    version: dialect,
  );
  try {
    switch ('p${op.substring(1)}') {
      case 'psealed':
        return 'ok';
      case 'pdelete':
        await pool.deleteFile('dir/here.bin');
        return 'ok';
      case 'pecho':
        await pool.echo();
        return 'ok';
      case 'pstat':
        final s = await pool.stat('dir/file.bin');
        return [s.size, s.modified.millisecondsSinceEpoch];
      case 'plist':
        final entries = await pool.listDirectory('dir');
        return [for (final e in entries.take(20)) e.name.length];
      case 'popen':
        // An open, its size, and the close, each async.
        final (h, size) = await pool.openFileWithSize('dir/file.bin');
        await pool.closeHandle(h);
        return size;
      case 'pread':
        final h = await pool.openFile('dir/file.bin');
        final sizes = <int>[];
        try {
          for (final n in [1, 100, 4096]) {
            final data = await pool.readFromHandle(h, length: n);
            sizes.add(data.length);
            var x = 0;
            for (final b in data) {
              x ^= b;
            }
            sizes.add(x & 0);
          }
        } finally {
          await pool.closeHandle(h);
        }
        return sizes;
      case 'pwrite':
        final h = await pool.openFileWrite('dir/file.bin');
        try {
          await Future.wait([
            for (final n in [1, 4096, 70000])
              pool.writeToHandle(h, Uint8List(n)..fillRange(0, n, 0x41)),
          ]);
        } finally {
          await pool.closeHandle(h);
        }
        return 'ok';
      case 'preadbytes':
        final bytes = await pool.readFile('dir/file.bin');
        return [bytes.length, ...bytes.toSet()];
      case 'prangebytes':
        final bytes = await pool.readFileRange('dir/file.bin', length: 200000);
        return [bytes.length, ...bytes.toSet()];
      case 'pwritefile':
        await pool.writeFile('dir/file.bin', Uint8List(3 << 20));
        return 'ok';
      case 'pupload':
        final dir = await Directory.systemTemp.createTemp('dart_smb2_up_');
        try {
          final file = File('${dir.path}/up.bin')
            ..writeAsBytesSync(Uint8List(3 << 20));
          await pool.uploadFile(file.path, 'dir/file.bin');
        } finally {
          await dir.delete(recursive: true);
        }
        return 'ok';
      case 'pcopy':
        await pool.copy('dir/file.bin', 'dir/copy.bin', overwrite: true);
        return 'ok';
      case 'preadfile':
        return (await pool.readFile('dir/file.bin')).length;
      case 'pcompounds':
        // The bytes, and the reads that went with their open.
        final n = (await pool.readFile('dir/file.bin')).length;
        return [n, await poolWorkers(pool).single.fileCompounds()];
      case 'prange':
        return (await pool.readFileRange(
          'dir/file.bin',
          length: 200000,
        )).length;
      case 'pwith':
        return await pool.withFile('dir/file.bin', (f) async {
          return (await f.read(length: 100)).length;
        });
      case 'pstream':
        var n = 0;
        await for (final chunk in pool.streamFile(
          'dir/file.bin',
          chunkSize: 65536,
        )) {
          n += chunk.length;
        }
        return n;
      default:
        throw ArgumentError(op);
    }
  } finally {
    await pool.disconnect();
  }
}
