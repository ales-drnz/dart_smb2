// The PDUs of a cancelled call, and what the server keeps open after it.
//
// A proxy that reads the SMB2 headers holds the compound of a call until the
// CANCELs of its members come, passes the compound, waits, and passes only
// the CANCELs of the chosen members.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';

import '../test/integration/_fixture.dart';

const names = ['NEGOTIATE', 'SETUP', 'LOGOFF', 'TCON', 'TDIS', 'CREATE', 'CLOSE', 'FLUSH', 'READ', 'WRITE', 'LOCK', 'IOCTL', 'CANCEL', 'ECHO', 'QDIR', 'NOTIFY', 'QINFO', 'SINFO', 'BREAK'];
final clock = Stopwatch()..start();

class Member {
  Member(this.cmd, this.mid);
  final String cmd;
  final int mid;
  final List<String> replies = [];
  String cancel = '-';
}

class Call {
  Call(this.path, this.members);
  final String path;
  final List<Member> members;
  final List<String> log = [];
  String get pattern => members.map((m) => '${m.cmd}(cancel ${m.cancel} => ${m.replies.join(",")})').join(' ');
}

Iterable<(int, ByteData)> pdus(Uint8List frame) sync* {
  var at = 4;
  while (at + 64 <= frame.length) {
    final d = ByteData.sublistView(frame, at);
    if (d.getUint32(0, Endian.little) != 0x424d53fe) return;
    yield (at, d);
    final next = d.getUint32(20, Endian.little);
    if (next == 0) return;
    at += next;
  }
}

class Proxy {
  late ServerSocket listener;
  String target = '';
  bool Function(int index, int count) which = (_, _) => true;
  Duration gap = Duration.zero;
  Call? call;

  /// Set: nothing is held or dropped, and this cancels the call once its
  /// compound has gone to the server.
  void Function()? cancelNow;

  Future<void> start() async {
    listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    listener.listen((client) async {
      final up = await Socket.connect(server.address, server.port);
      client.setOption(SocketOption.tcpNoDelay, true);
      up.setOption(SocketOption.tcpNoDelay, true);
      up.done.ignore();
      client.done.ignore();
      Uint8List? held;
      var cancels = <Uint8List>[];
      Future<void> release() async {
        final h = held!, c = cancels;
        held = null;
        cancels = [];
        final here = call!;
        here.log.add('${clock.elapsedMicroseconds} > ${here.members.map((m) => '${m.cmd}#${m.mid}').join('+')}');
        up.add(h);
        if (gap > Duration.zero) {
          await up.flush();
          final until = clock.elapsed + gap;
          while (clock.elapsed < until) {}
        }
        for (final f in c) {
          final mid = pdus(f).first.$2.getInt64(24, Endian.little);
          final i = here.members.indexWhere((m) => m.mid == mid);
          final ok = i < 0 || which(i, here.members.length);
          if (i >= 0) here.members[i].cancel = ok ? 'yes' : 'no';
          here.log.add('${clock.elapsedMicroseconds} > CANCEL#$mid ${ok ? '' : 'dropped'}');
          if (ok) up.add(f);
        }
      }

      frames(client, (f) {
        final list = pdus(f).toList();
        if (list.isNotEmpty && target.isNotEmpty) {
          final (at, d) = list.first;
          final cmd = d.getUint16(12, Endian.little);
          if (cmd == 5) {
            final off = d.getUint16(64 + 44, Endian.little), len = d.getUint16(64 + 46, Endian.little);
            final name = String.fromCharCodes([for (var i = 0; i < len; i += 2) d.getUint16(off + i, Endian.little)]);
            if (name.replaceAll(r'\', '/') == target && call == null) {
              final here = call = Call(target, [for (final (_, e) in list) Member(names[e.getUint16(12, Endian.little)], e.getInt64(24, Endian.little))]);
              if (cancelNow case final cancel?) {
                here.log.add('${clock.elapsedMicroseconds} > ${here.members.map((m) => '${m.cmd}#${m.mid}').join('+')}');
                up.add(f);
                gap == Duration.zero ? cancel() : Timer(gap, cancel);
                return;
              }
              held = f;
              Timer(const Duration(milliseconds: 60), () {
                if (held != null && identical(call, here)) unawaited(release());
              });
              return;
            }
          }
          if (cancelNow != null && cmd == 12) {
            final mid = d.getInt64(24, Endian.little);
            for (final m in call?.members ?? <Member>[]) {
              if (m.mid == mid) m.cancel = 'yes';
            }
            call?.log.add('${clock.elapsedMicroseconds} > CANCEL#$mid');
          }
          if (held != null) {
            cancels.add(f);
            if (cancels.length == call!.members.length) unawaited(release());
            return;
          }
        }
        up.add(f);
      }, up.destroy);
      frames(up, (f) {
        final here = call;
        if (here != null) {
          for (final (_, d) in pdus(f)) {
            final mid = d.getInt64(24, Endian.little);
            final st = d.getUint32(8, Endian.little).toRadixString(16);
            for (final m in here.members) {
              if (m.mid == mid) {
                m.replies.add(st);
                here.log.add('${clock.elapsedMicroseconds} < ${m.cmd}#$mid $st');
              }
            }
          }
        }
        client.add(f);
      }, client.destroy);
    });
  }

  void frames(Socket s, void Function(Uint8List) each, void Function() gone) {
    var rest = Uint8List(0);
    s.listen((data) {
      final b = BytesBuilder(copy: false)..add(rest)..add(data);
      rest = b.takeBytes();
      while (rest.length >= 4) {
        final n = 4 + (rest[1] << 16 | rest[2] << 8 | rest[3]);
        if (rest.length < n) break;
        each(Uint8List.sublistView(rest, 0, n));
        rest = rest.sublist(n);
      }
    }, onDone: gone, onError: (Object _) => gone());
  }
}

typedef Op = Future<Object?> Function(Smb2Pool p, String f, Smb2CancelToken t);
final ops = <String, Op>{
  'read16K': (p, f, t) => p.readFile(f, cancelToken: t),
  'read6M': (p, f, t) => p.readFile(f, cancelToken: t),
  'range512K': (p, f, t) => p.readFileRange(f, offset: 10, length: 512 << 10, cancelToken: t),
  'open': (p, f, t) async => (await p.openFile(f, cancelToken: t)).close(),
  'stat': (p, f, t) => p.stat(f, cancelToken: t),
  'write16K': (p, f, t) => p.writeFile(f, Uint8List(16384), cancelToken: t),
  'delete': (p, f, t) => p.deleteFile(f, cancelToken: t),
  'list': (p, f, t) => p.listDirectory(f, cancelToken: t),
};

Future<Set<String>> openOnServer() async {
  final r = await Process.run('pwsh', ['-NoProfile', '-Command', 'Get-SmbOpenFile | ForEach-Object { \$_.ShareRelativePath }']);
  if (r.exitCode != 0) stdout.writeln(r.stderr);
  return {for (final l in (r.stdout as String).split('\n')) l.trim().replaceAll(r'\', '/')};
}

Future<void> main(List<String> args) async {
  final reps = int.parse(args.elementAtOrNull(0) ?? '10');
  final win = server.kind == ServerKind.windows;
  final scratch = Scratch('cancels')..create();
  final direct = connectClient();
  final proxy = Proxy();
  await proxy.start();
  var n = 0;
  final filters = <String, bool Function(int, int)>{
    'natural': (_, _) => true,
    'all': (_, _) => true,
    'none': (_, _) => false,
    'first only': (i, _) => i == 0,
    'middle only': (i, c) => i > 0 && i < c - 1,
    'last only': (i, c) => i == c - 1,
    'all but last': (i, c) => i < c - 1,
  };
  for (final MapEntry(key: filter, value: which) in filters.entries) {
    final pool = await connectPool(workers: 1, host: '127.0.0.1:${proxy.listener.port}');
    proxy.which = which;
    final calls = <(String, Call)>[];
    for (final MapEntry(key: name, value: op) in ops.entries) {
      for (final gap in [0, 50, 200, 1000]) {
        proxy.gap = Duration(microseconds: gap);
        final natural = filter == 'natural';
        for (var i = 0; i < (natural ? 5 * reps : reps); i++) {
          final f = scratch.path('c${n++}');
          name == 'list' ? direct.mkdir(f) : direct.writeFile(f, Uint8List(name == 'read16K' ? 16384 : 6 << 20));
          proxy
            ..call = null
            ..target = f;
          final t = Smb2CancelToken();
          proxy.cancelNow = natural ? t.cancel : null;
          final o = op(pool, f, t).then<void>((_) {}, onError: (Object _) {});
          final from = clock.elapsedMilliseconds;
          while (proxy.call == null && clock.elapsedMilliseconds < from + 500) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          if (!natural) t.cancel();
          await o;
          await Future<void>.delayed(const Duration(milliseconds: 5));
          final c = proxy.call;
          proxy.target = '';
          for (var k = 0; k < 3; k++) {
            await pool.stat('');
          }
          proxy.call = null;
          if (c == null) {
            stdout.writeln('CANCELS $name: its CREATE was not seen');
          } else {
            calls.add(('$name gap=$gap', c));
          }
        }
      }
    }
    await Future<void>.delayed(const Duration(seconds: 2));
    final open = win ? await openOnServer() : <String>{};
    final rows = <String, (int, int)>{}, example = <String, Call>{};
    for (final (what, c) in calls) {
      final kept = open.any((x) => x.endsWith(c.path));
      final op = what.split(' ').first;
      final key = '$op | ${c.pattern}${kept ? ' | KEPT OPEN' : ''}';
      final (a, b) = rows[key] ?? (0, 0);
      rows[key] = (a + 1, b);
      example.putIfAbsent(key, () => c);
    }
    for (final MapEntry(key: key, value: (a, _)) in rows.entries) {
      stdout.writeln('CANCELS [$filter] $a x $key');
      if (key.contains('KEPT')) {
        for (final l in example[key]!.log) {
          stdout.writeln('CANCELS      $l');
        }
      }
    }
    stdout.writeln('CANCELS [$filter] kept open: ${calls.where((c) => open.any((x) => x.endsWith(c.$2.path))).length} of ${calls.length}');
    await pool.disconnect();
  }
  exit(0);
}
