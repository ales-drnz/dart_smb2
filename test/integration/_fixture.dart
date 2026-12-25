// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Shared setup of the integration suites: the Samba container's settings
/// (from `.env.test`, or the defaults of `.env.test.example`), connected
/// clients and pools, and a scratch directory per suite on the share.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dart_smb2/dart_smb2.dart';
// ignore: implementation_imports, the fault injection is package-internal
import 'package:dart_smb2/src/pool/test_hooks.dart';
import 'package:test/test.dart';

import '../_helpers/helpers.dart';

export '../_helpers/helpers.dart';

/// The seed file `bootstrap.dart` keeps on the share: 1 MiB of zeros.
const seedFile = 'dart_smb2_seed.bin';

/// Size of [seedFile].
const seedSize = 1024 * 1024;

/// The Samba container's settings.
final class TestServer {
  final String host;
  final int port;
  final String share;
  final String user;
  final String password;

  const TestServer(this.host, this.port, this.share, this.user, this.password);

  /// Reads `test/integration/.env.test`, falling back to the example file.
  factory TestServer.load() {
    var file = File('test/integration/.env.test');
    if (!file.existsSync()) file = File('test/integration/.env.test.example');
    final env = <String, String>{};
    for (final line in file.readAsLinesSync()) {
      final t = line.trim();
      final eq = t.indexOf('=');
      if (t.isEmpty || t.startsWith('#') || eq <= 0) continue;
      env[t.substring(0, eq).trim()] = t.substring(eq + 1).trim();
    }
    final port = env['SMB2_HOST_PORT'] ?? '445';
    return TestServer(
      port == '445' ? '127.0.0.1' : '127.0.0.1:$port',
      int.parse(port),
      env['SMB2_SHARE'] ?? 'public',
      env['SMB2_USER'] ?? 'testuser',
      env['SMB2_PASS'] ?? 'testpass',
    );
  }
}

/// The server of this run.
final server = TestServer.load();

/// The share of the container that allows guests (docker-compose.yml): the
/// directory of [TestServer.share], read only.
const guestShare = 'guest';

/// The container's account whose password is empty (docker-compose.yml).
const emptyPasswordUser = 'nopass';

/// A connected sync client.
Smb2Client connectClient() => Smb2Client()
  ..connect(
    host: server.host,
    share: server.share,
    user: server.user,
    password: server.password,
  );

/// Whether the pools of [connectPool] are pipelined by default: set
/// `SMB2_TEST_PIPELINED=1` to run the suites against pipelined workers.
final bool pipelinedRun = Platform.environment['SMB2_TEST_PIPELINED'] == '1';

/// The name of the Samba container, for `docker exec`: `dart-smb2-test`,
/// or `SMB2_CONTAINER` from `.env.test` for a container of another name.
final String containerName = () {
  var file = File('test/integration/.env.test');
  if (!file.existsSync()) file = File('test/integration/.env.test.example');
  for (final line in file.readAsLinesSync()) {
    final t = line.trim();
    if (t.startsWith('SMB2_CONTAINER=')) {
      return t.substring('SMB2_CONTAINER='.length).trim();
    }
  }
  return 'dart-smb2-test';
}();

/// A connected pool, to the server or to [host] (a [TcpProxy]'s),
/// pipelined when [pipelined] is set or, by default, in a [pipelinedRun].
/// With [joined], once every worker has joined it.
Future<Smb2Pool> connectPool({
  int workers = 2,
  int interactiveWorkers = 0,
  Duration? timeout,
  Duration? connectTimeout,
  String? host,
  Duration idleCheck = const Duration(minutes: 1),
  bool? pipelined,
  Duration resumeWithin = const Duration(seconds: 30),
  bool joined = true,
}) async {
  final pool = await Smb2Pool.connect(
    host: host ?? server.host,
    share: server.share,
    user: server.user,
    password: server.password,
    workers: workers,
    interactiveWorkers: interactiveWorkers,
    timeout: timeout ?? const Duration(seconds: 30),
    connectTimeout: connectTimeout,
    idleCheck: idleCheck,
    pipelined: pipelined ?? pipelinedRun,
    resumeWithin: resumeWithin,
  );
  if (joined) await poolJoined(pool);
  return pool;
}

/// The next events of [events] until [done] holds for what arrived.
Future<List<Smb2ChangeEvent>> collect(
  StreamIterator<Smb2ChangeEvent> events,
  bool Function(List<Smb2ChangeEvent> got) done,
) async {
  final got = <Smb2ChangeEvent>[];
  while (!done(got)) {
    if (!await events.moveNext().timeout(const Duration(seconds: 15))) break;
    got.add(events.current);
  }
  return got;
}

/// Where [sharePath] lies on this machine: the share is a bind mount of
/// `volumes/share`, so a test can make what SMB cannot, such as a
/// symbolic link that Samba follows.
String hostPath(String sharePath) =>
    'test/integration/volumes/share/$sharePath';

/// The handles open on [sharePath] in the container, from `smbstatus`.
Future<int> openCountOn(String sharePath) async {
  final status = await Process.run('docker', [
    'exec',
    containerName,
    'smbstatus',
    '-L',
  ]);
  return RegExp(
    '\\s${RegExp.escape(sharePath)}\\s',
  ).allMatches(status.stdout as String).length;
}

/// The sessions [user] has open on the container, from `smbstatus`: a line
/// each, with the dialect, the encryption and the signing.
Future<List<String>> sessionsOf(String user) async {
  final status = await Process.run('docker', [
    'exec',
    containerName,
    'smbstatus',
    '-b',
  ]);
  return RegExp(
    '^\\s*\\d+\\s+$user\\s.*',
    multiLine: true,
  ).allMatches(status.stdout as String).map((m) => m[0]!).toList();
}

/// A directory of its own on the share for one suite, so suites never see
/// each other's files. Created by [create], removed with everything in it
/// by [delete].
final class Scratch {
  /// Share-relative path of the directory.
  final String dir;

  Scratch(String suite)
    : dir =
          '$scratchPrefix${suite}_${Random().nextInt(1 << 32).toRadixString(16)}';

  /// [name] inside the directory.
  String path(String name) => '$dir/$name';

  /// Creates the directory.
  void create() {
    final c = connectClient();
    try {
      c.mkdir(dir);
    } finally {
      c.disconnect();
    }
  }

  /// Removes the directory and its content.
  void delete() {
    final c = connectClient();
    try {
      deleteTree(c, dir);
    } finally {
      c.disconnect();
    }
  }
}

/// The prefix of every [Scratch] directory.
const scratchPrefix = 'zz_';

/// Removes [dir] on the share and everything in it.
void deleteTree(Smb2Client c, String dir) {
  for (final e in c.listDirectory(dir)) {
    final p = '$dir/${e.name}';
    e.isDirectory ? deleteTree(c, p) : c.deleteFile(p);
  }
  c.rmdir(dir);
}

/// What a [TcpProxy] does with a new connection.
enum ProxyMode {
  /// Passes it through to the server.
  forward,

  /// Accepts it and closes it at once.
  refuse,

  /// Accepts it and never answers.
  blackhole,
}

/// A TCP proxy in front of the Samba container that a test can break:
/// cut its connections, freeze them, or refuse or swallow new ones. Pools
/// reach it at [host].
final class TcpProxy {
  final ServerSocket _server;
  final List<_Link> _links = [];
  final List<Socket> _swallowed = [];

  /// What happens to the next connections.
  ProxyMode mode = ProxyMode.forward;

  /// Whether the next connections start with their replies held, as after
  /// [holdReplies].
  bool holdNewReplies = false;

  /// Whether a connection passes no reply any more once it has carried the
  /// data of a write; the others go on.
  bool holdWrites = false;

  /// How late the requests of the next connections reach the server.
  Duration requestDelay = Duration.zero;

  /// [requestDelay] of the next connection alone, which sets it back to null.
  Duration? oneRequestDelay;

  /// How many bytes per second of replies the next connections pass, as a
  /// slow link; null for as many as come.
  int? replyRate;

  /// Sees what the clients send, just before it is passed on.
  void Function(List<int> data)? onRequest;

  TcpProxy._(this._server);

  /// A proxy on a free port of the loopback.
  static Future<TcpProxy> start() async {
    final proxy = TcpProxy._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    proxy._server.listen(proxy._accept);
    return proxy;
  }

  /// The host to connect a pool to.
  String get host => '127.0.0.1:${_server.port}';

  /// Connections passed through so far.
  int get forwarded => _links.length;

  Future<void> _accept(Socket client) async {
    switch (mode) {
      case ProxyMode.refuse:
        client.destroy();
      case ProxyMode.blackhole:
        _swallowed.add(client);
        client.done.ignore();
        client.listen((_) {}, onError: (Object _) {}, cancelOnError: true);
      case ProxyMode.forward:
        // ignore: close_sinks, the link closes it
        final Socket upstream;
        try {
          upstream = await Socket.connect('127.0.0.1', server.port);
        } on SocketException {
          client.destroy();
          return;
        }
        final delay = oneRequestDelay ?? requestDelay;
        oneRequestDelay = null;
        late final _Link link;
        link = _Link(client, upstream, delay, replyRate, (data) {
          onRequest?.call(data);
          if (holdWrites && data.length > 8000) link._down.pause();
        });
        if (holdNewReplies) link._down.pause();
        _links.add(link);
    }
  }

  /// Cuts connection [index] (in the order they were made), or every one.
  void drop([int? index]) {
    for (final l in index == null ? _links : [_links[index]]) {
      l.close();
    }
  }

  /// Stops passing data on the open connections, as a server that hangs.
  void freeze() {
    for (final l in _links) {
      l.pause();
    }
  }

  /// Passes data again after [freeze].
  void thaw() {
    for (final l in _links) {
      l.resume();
    }
  }

  /// Holds the server's replies on the open connections, and lets the
  /// requests through: a server slow to answer.
  void holdReplies() {
    for (final l in _links) {
      l._down.pause();
    }
  }

  /// Passes the replies again after [holdReplies].
  void releaseReplies() {
    for (final l in _links) {
      l._down.resume();
    }
  }

  /// Bytes the clients have sent to the server, on every connection.
  int get sentBytes => _links.fold(0, (n, l) => n + l.sent);

  /// Bytes the server has sent to the clients, on every connection.
  int get receivedBytes => _links.fold(0, (n, l) => n + l.received);

  /// Closes the proxy and every connection.
  Future<void> close() async {
    drop();
    for (final s in _swallowed) {
      s.destroy();
    }
    await _server.close();
  }
}

/// Gives every test of the suite a [TcpProxy] of its own, through [use], and
/// checks that no worker a test started outlives it. Call it in `main`.
void proxyPerTest(void Function(TcpProxy proxy) use) {
  late TcpProxy proxy;
  var alive = 0;
  setUp(() async {
    use(proxy = await TcpProxy.start());
    alive = Worker.debugAlive;
  });
  tearDown(() async {
    await proxy.close();
    await eventually(() => Worker.debugAlive == alive);
  });
}

/// One proxied connection.
final class _Link {
  final Socket client;
  final Socket upstream;
  late final StreamSubscription<List<int>> _up;
  late final StreamSubscription<List<int>> _down;

  /// Bytes passed from the client to the server.
  int sent = 0;

  /// Bytes passed from the server to the client.
  int received = 0;

  _Link(
    this.client,
    this.upstream,
    Duration delay,
    int? replyRate,
    void Function(List<int> data) onRequest,
  ) {
    // A cut connection fails its pending writes: nobody waits for them.
    client.done.ignore();
    upstream.done.ignore();
    _up = client.listen(
      (data) {
        sent += data.length;
        onRequest(data);
        if (delay == Duration.zero) {
          _send(upstream, data);
        } else {
          Timer(delay, () => _send(upstream, data));
        }
      },
      onDone: close,
      onError: (Object _) => close(),
    );
    _down = upstream.listen(
      (data) {
        received += data.length;
        if (replyRate == null) {
          _send(client, data);
        } else {
          _down.pause(_trickle(data, replyRate));
        }
      },
      onDone: close,
      onError: (Object _) => close(),
    );
  }

  /// Passes [data] to the client at [rate] bytes per second.
  Future<void> _trickle(List<int> data, int rate) async {
    const step = Duration(milliseconds: 50);
    final part = max(1, rate * step.inMilliseconds ~/ 1000);
    for (var at = 0; at < data.length; at += part) {
      _send(client, data.sublist(at, min(at + part, data.length)));
      await Future<void>.delayed(step);
    }
  }

  static void _send(Socket to, List<int> data) {
    try {
      to.add(data);
    } on Object {
      // Closed under us: the other side sees it on its own.
    }
  }

  void pause() {
    _up.pause();
    _down.pause();
  }

  void resume() {
    _up.resume();
    _down.resume();
  }

  void close() {
    client.destroy();
    upstream.destroy();
  }
}
