// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Drives a subset of the hostile-server cases against the pinned
/// binary through `Smb2Client` and `Smb2Pool`, and holds each one to what
/// the Dart layer makes of it: the result, or the type of the error.
///
/// The fake server is libsmb2-scripts' verify/hostile/hostile_server.py.
/// Point the suite at that directory and run it on its own preset:
///
///     DART_SMB2_HOSTILE_DIR=../libsmb2-scripts/verify/hostile \
///         dart test -P hostile test/hostile
///
/// Each case runs the client in a child process (hostile_client.dart,
/// built once), so a crash or a hang of the VM is an outcome this suite
/// reports rather than the end of the run. The server says when it sends
/// what the case is about, so one the client never reaches fails too.
@Tags(['hostile'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// A case of hostile_cases.py, the op of hostile_client.dart that reaches
/// it, and what the client prints: `{'result': ...}`, or `{'error': type}`.
typedef Case = (String name, String op, Map<String, Object?> outcome);

Map<String, Object?> ok(Object? result) => {'result': result};
Map<String, Object?> fails(String type) => {'error': type};

/// The bytes the ops `read` and `pread` get from the fake file.
final whole = ok([1, 0, 100, 0, 4096, 0]);

/// The well-behaved server: what the others are compared with.
final baselines = <Case>[
  ('none', 'echo', ok('ok')),
  ('none', 'read', whole),
  ('none', 'pecho', ok('ok')),
  ('none', 'pread', whole),
  ('none', 'plist', ok([28, 4, 8])),
  ('none', 'popen', ok(300000)),
  ('none', 'pwrite', ok('ok')),
];

final syncCases = <Case>[
  // A READ of more than was asked breaks the connection before a byte lands
  // past the caller's buffer.
  ('read_datalen_gt_asked_all_sent', 'read', fails('connection')),
  ('read_datalen_asked_plus1', 'read', fails('connection')),
  ('read_datalen_1m_for_100', 'read', fails('connection')),
  ('read_datalen_ffffffff', 'read', fails('connection')),
  ('read_datalen_gt_sent_consistent', 'read', fails('connection')),
  // A WRITE that counts more than was sent. libsmb2 refuses it, and so does
  // the Dart side after it (_overrun).
  ('write_count_gt_sent', 'write', fails('io')),
  ('write_count_sent_plus1', 'write', fails('io')),
  ('write_count_ffffffff', 'write', fails('io')),
  // The length of the NetBIOS packet.
  ('nb_len_00ffffff_close_echo', 'echo', fails('connection')),
  ('nb_len_63_echo', 'echo', fails('connection')),
  // The decoders of a listing, a stat and a link. The name of a stat is not
  // read, so its length does no harm.
  ('qdir_next_entry_ffffffff', 'list', fails('unknown')),
  ('qdir_name_length_ffffffff', 'list', fails('unknown')),
  ('qinfo_all_info_name_length_ffffffff', 'stat', ok([300000, 1755526400000])),
  ('readlink_substitute_len_ffff', 'readlink', fails('connection')),
  ('readlink_buffer_cut_8', 'readlink', fails('connection')),
  // Share enumeration (DCE/RPC NDR).
  ('shareenum_count_ffffffff', 'shares', fails('unknown')),
  ('shareenum_string_actual_gt_max', 'shares', fails('unknown')),
  ('shareenum_stub_cut_mid_string', 'shares', fails('unknown')),
  // The acknowledgement of a break had no callback, and the reply to it
  // made the client call address 0: the VM died with SIGSEGV.
  ('unsolicited_oplock_break_x5', 'echo', ok('ok')),
  ('unsolicited_oplock_break_flood', 'echo', ok('ok')),
  // A reply that stopped after its header, or a session setup that never
  // ended, kept the call waiting whatever the timeout said.
  ('negotiate_header_only', 'echo', fails('timeout')),
  ('nb_len_plus100_stall_negotiate', 'echo', fails('timeout')),
  ('session_setup2_body_cut_to_4', 'echo', fails('timeout')),
  ('tree_connect_header_only', 'echo', fails('timeout')),
  ('ss_more_processing_forever', 'echo', fails('accessDenied')),
  ('echo_header_only', 'echo', fails('timeout')),
  ('read_header_only', 'read', fails('timeout')),
  ('read_datalen_gt_sent_stall', 'read', fails('timeout')),
];

/// Through a pipelined worker, whose reads, listings, opens, closes, stats
/// and echoes are libsmb2's async calls. A reply that breaks the connection
/// has the pool reconnect and repeat a read, which then succeeds, never
/// with bytes past what was asked.
final pipelinedCases = <Case>[
  ('write_count_gt_sent', 'pwrite', fails('io')),
  ('write_count_sent_plus1', 'pwrite', fails('io')),
  ('write_count_ffffffff', 'pwrite', fails('io')),
  ('write_count_0', 'pwrite', fails('io')),
  ('write_count_short', 'pwrite', ok('ok')),
  ('read_datalen_gt_asked_all_sent', 'pread', whole),
  ('read_datalen_asked_plus1', 'pread', whole),
  ('read_datalen_1m_for_100', 'pread', whole),
  ('read_datalen_ffffffff', 'pread', whole),
  ('read_datalen_gt_sent_consistent', 'pread', whole),
  ('read_header_only', 'pread', whole),
  ('read_datalen_gt_sent_stall', 'pread', whole),
  ('qinfo_all_info_name_length_ffffffff', 'pstat', ok([300000, 1755526400000])),
  ('echo_header_only', 'pecho', fails('connection')),
  ('nb_len_00ffffff_close_echo', 'pecho', fails('connection')),
  ('unsolicited_oplock_break_flood', 'pecho', ok('ok')),
];

/// A server may answer a READ with fewer bytes than the file has there. The
/// fake file is 300000 bytes and its first READ, the one in the compound
/// with the open, gets 7: the call reads the rest instead of taking them
/// for the end of the file.
final shortReadCases = <Case>[
  ('read_short_first', 'readfile', ok(300000)),
  ('read_short_first', 'readrange', ok(200000)),
  ('read_short_first', 'preadfile', ok(300000)),
  ('read_short_first', 'prange', ok(200000)),
  ('read_short_first', 'pstream', ok(300000)),
];

/// A delete is an open, a SET_INFO that marks the file and a close. Only when
/// the open is denied is it sent again another way, for the symbolic links of
/// ksmbd; the fake server says yes to that one, and deletes nothing.
final deleteCases = <Case>[
  for (final op in ['delete', 'pdelete']) ...[
    ('compound_unlink_create_denied', op, ok('ok')),
    ('compound_unlink_setinfo_fails', op, fails('accessDenied')),
    ('compound_unlink_close_fails', op, fails('accessDenied')),
  ],
];

/// A server of SMB 2.0.2 keeps MaxReadSize and MaxTransactSize at 64 KiB.
/// The first read goes with the open all the same, as large as one request
/// carries, and so does the next part's: the bytes, and the compounds.
final smallMaxCases = <Case>[
  ('neg_max_sizes_65536', 'pcompounds', ok([300000, 2])),
  ('neg_max_sizes_65536', 'rangecompounds', ok([200000, 1])),
  ('neg_max_sizes_65536', 'readfile', ok(300000)),
  ('neg_max_sizes_65536', 'readrange', ok(200000)),
  ('neg_max_sizes_65536', 'prange', ok(200000)),
  ('neg_max_sizes_65536', 'pstream', ok(300000)),
];

/// A whole read that takes more than one open is of one file, the last, when
/// another takes its place in between: 0x42 is each byte of the second.
final replacedCases = <Case>[
  for (final by in ['', 'y', 'p']) ...[
    ('replaced_between_opens', '${by}readbytes', ok([300000, 0x42])),
    ('replaced_after_short_read', '${by}readbytes', ok([300000, 0x42])),
    ('replaced_after_short_read', '${by}rangebytes', ok([200000, 0x42])),
  ],
];

/// A server may find its disk full only when the file is closed. What the
/// package wrote whole then fails, and an upload leaves the file it was to
/// replace.
final diskFullCases = <Case>[
  for (final op in [
    'writefile',
    'writechunked',
    'ywritefile',
    'pwritefile',
    'yupload',
    'pupload',
    'ycopy',
    'pcopy',
  ])
    ('close_disk_full', op, fails('diskFull')),
];

/// The bytes of a read are all there when the file is closed: a server that
/// refuses the close takes nothing from it.
final refusedCloseCases = <Case>[
  for (final by in ['', 'p']) ...[
    ('close_refused', '${by}readfile', ok(300000)),
    ('close_refused', by == '' ? 'readrange' : 'prange', ok(200000)),
  ],
];

/// The first read of a file brings part of it, the next is refused, and the
/// connection ends at the close: the caller is answered all the same.
final cutCloseCases = <Case>[
  for (final by in ['y', 'p'])
    for (final op in ['stream', 'with'])
      (
        'close_cut_after_refused_read',
        '$by$op',
        fails(by == 'y' ? 'inUse' : 'connection'),
      ),
];

/// A file read whole although its second read came short, or the connection
/// ended at its close: never cut, and no error.
final wholeFileCases = <Case>[
  for (final (op, size) in [('preadfile', 300000), ('prange', 200000)])
    ('close_cut_after_whole_read', op, ok(size)),
  ('second_read_short', 'preadfile', ok(300000)),
];

/// A server on SMB 3 with its encryption off. A client that asks for it is
/// refused for good: another try would end the same. On 3.1.1 the harness of
/// libsmb2-scripts checks it, as the fake server's sessions are guest there
/// and a password refuses them whatever the encryption.
final sealCases = <Case>[
  for (final server in ['300', '302'])
    for (final op in ['sealed', 'psealed', 'ysealed'])
      ('seal_off_$server', '$op:v$server', fails('accessDenied')),
];

String get _hostileDir {
  final d = Platform.environment['DART_SMB2_HOSTILE_DIR'];
  if (d == null || d.isEmpty) {
    throw StateError(
      'set DART_SMB2_HOSTILE_DIR to libsmb2-scripts/verify/hostile',
    );
  }
  return d;
}

final Map<String, String> _noPreload = {...Platform.environment}
  ..remove('LD_PRELOAD');

late final Directory _build;
String get _client => '${_build.path}/bundle/bin/hostile_client';

/// One client run against one case: what the client printed, and whether
/// the server got to send what the case is about.
Future<({Map<String, Object?> printed, bool fired})> run(
  String caseName,
  String op,
) async {
  final server = await Process.start('python3', [
    '$_hostileDir/hostile_server.py',
    '--port',
    '0',
    '--case',
    caseName,
  ], environment: _noPreload);
  final errors = StringBuffer();
  server.stderr.transform(utf8.decoder).listen(errors.write);
  final port = Completer<String?>();
  var fired = false;
  final said = server.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .forEach((line) {
        if (line.startsWith('PORT ')) port.complete(line.substring(5));
        if (line == 'FIRED') fired = true;
      })
      .whenComplete(() {
        if (!port.isCompleted) port.complete(null);
      });

  try {
    final listening = await port.future;
    if (listening == null) fail('the fake server did not start: $errors');
    final client = await Process.run(_client, [
      listening,
      op,
    ], environment: _noPreload).timeout(const Duration(seconds: 30));
    // A crash of the VM prints a dump instead of the line of JSON.
    if (client.exitCode != 0) {
      fail(
        'the client ended with ${client.exitCode}\n'
        '${client.stdout}${client.stderr}',
      );
    }
    final line = const LineSplitter().convert(client.stdout as String).first;
    server.kill();
    await said;
    return (printed: jsonDecode(line) as Map<String, Object?>, fired: fired);
  } finally {
    server.kill();
    await server.exitCode;
  }
}

void main() {
  setUpAll(() async {
    _build = await Directory.systemTemp.createTemp('dart_smb2_hostile_');
    final built = await Process.run(Platform.resolvedExecutable, [
      'build',
      'cli',
      '--target',
      'test/hostile/hostile_client.dart',
      '--output',
      _build.path,
    ], environment: _noPreload);
    if (built.exitCode != 0) fail('${built.stdout}${built.stderr}');
  });
  tearDownAll(() => _build.delete(recursive: true));

  for (final (what, cases) in [
    ('a server that behaves', baselines),
    ('a client', syncCases),
    ('a pipelined worker', pipelinedCases),
    ('a short first read is not the end of the file', shortReadCases),
    ('a delete the server denies', deleteCases),
    ('MaxReadSize and MaxTransactSize of 64 KiB', smallMaxCases),
    ('a file replaced between two opens', replacedCases),
    ('a disk found full at the close', diskFullCases),
    ('a close refused after a read', refusedCloseCases),
    ('a connection that ends at the close', cutCloseCases),
    ('a whole file all the same', wholeFileCases),
    ('a server without encryption', sealCases),
  ]) {
    group(what, () {
      for (final (name, op, outcome) in cases) {
        test('$name ($op)', () async {
          final (:printed, :fired) = await run(name, op);
          printOnFailure('$printed');
          expect(switch (printed) {
            {'error': {'type': final Object? type}} => {'error': type},
            _ => printed,
          }, outcome);
          expect(
            fired,
            isTrue,
            reason: 'the server never got to send what the case is about',
          );
        });
      }
    });
  }

  // libsmb2 passes the failed reply as a negative errno and records its NT
  // status on the context: the exception carries that status.
  test('a CHANGE_NOTIFY the server refuses is notSupported, with its NT '
      'status', () async {
    final (:printed, fired: _) = await run('none', 'watch');
    expect(
      printed['error'],
      allOf(
        containsPair('type', 'notSupported'),
        containsPair('ntStatus', 0xC00000BB),
      ),
    );
  });
}
