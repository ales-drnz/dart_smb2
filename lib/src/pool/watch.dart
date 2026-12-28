// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The isolate behind [Smb2Pool.watch]: a connection of its own that waits
/// for change notifications, so the pool's workers stay free for calls.
///
/// @docImport 'pool.dart';
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import 'package:meta/meta.dart';

import '../ffi/wake.dart';
import '../smb2_client.dart';
import '../smb2_exception.dart';
import '../smb2_types.dart';
import 'protocol.dart';

/// What the pool tells a watch isolate, each with the count of the messages
/// so far as a token on its wake-up channel.
@internal
enum WatchCommand {
  /// Ends the watch.
  stop,

  /// No echo and no reconnect until the next [check].
  pause,

  /// Checks the connection, or tries the next reconnect, now.
  check,
}

/// What a watch isolate watches, and where it reports.
@internal
final class WatchInit {
  /// Where the isolate sends its [SendPort], the changes (lists of
  /// [Smb2ChangeEvent]) and a [Failure] that ends the watch.
  final SendPort replies;

  /// The pool's connection settings.
  final ConnectParams params;

  /// The watched directory.
  final String path;

  /// Whether the watch covers the whole tree.
  final bool recursive;

  /// The [Smb2ChangeFilter] mask.
  final int filter;

  /// The read end of the channel the pool signals after each
  /// [WatchCommand]: the isolate waits on it and on its socket, and turns to
  /// its messages once it is readable.
  final int wakeFd;

  /// Whether the watch starts paused: see [WatchCommand.pause].
  final bool paused;

  /// How often an idle watch sends an echo: [debugWatchEcho].
  final Duration echoInterval;

  /// The settings of one watch.
  const WatchInit(
    this.replies,
    this.params, {
    required this.path,
    required this.recursive,
    required this.filter,
    required this.wakeFd,
    required this.paused,
    required this.echoInterval,
  });
}

/// How often an idle watch sends an echo, to notice a connection that died
/// without closing.
Duration debugWatchEcho = const Duration(seconds: 30);

/// How long a paused watch waits for a change at a time.
const Duration _pausedWait = Duration(days: 1);

/// The longest a watch's request may take: a stop waits for the one in
/// flight, since the isolate is never killed.
const Duration watchRequestTimeout = Duration(seconds: 5);

/// Entry point of a watch isolate.
///
/// Connects and starts the watch, then reports each batch of changes until
/// it is told to stop (each [WatchCommand] comes with a signal on its
/// wake-up channel, so the wait for the server ends at once). A network
/// failure is not the end: it reconnects, 1 to 32 seconds apart, starts the
/// watch again and reports a [Smb2ChangeAction.overflow], since changes may
/// have been missed meanwhile. Any other failure, or one before the first watch
/// started, is sent as a [Failure] and ends the isolate. The end of the
/// pool's isolate, which closes the wake-up channel, ends it too: at once in
/// a wait for the server, before the next try in one to reconnect (none is made
/// while paused).
///
/// Its requests time out after [watchRequestTimeout], or the pool's
/// timeout when shorter, so a stop is seen within a few seconds.
Future<void> watchMain(WatchInit init) async {
  final commands = _Commands(init);
  init.replies.send(commands.port.sendPort);
  final p = init.params;
  final timeout = p.timeout > Duration.zero && p.timeout < watchRequestTimeout
      ? p.timeout
      : watchRequestTimeout;
  // A stop sent before the isolate started arrives here.
  await Future<void>.delayed(Duration.zero);

  Smb2Client? client;
  Smb2Watcher? watcher;
  var abandoned = false;
  var started = false;
  var backoff = 1;
  final sinceEcho = Stopwatch();

  void drop() {
    if (abandoned) {
      // Nobody waits for the logoff.
      if (client case final c?) dropConnection(c);
      watcher = null;
      client = null;
      return;
    }
    try {
      watcher?.close();
    } on Object {
      // The connection is gone; disconnect frees what is left.
    }
    client?.disconnect();
    watcher = null;
    client = null;
  }

  try {
    while (!commands.stop) {
      try {
        if (watcher == null) {
          final c = client = Smb2Client()
            ..connect(
              host: p.host,
              share: p.share,
              user: p.user,
              password: p.password,
              domain: p.domain,
              timeout: timeout,
              connectTimeout:
                  p.connectTimeout != null && p.connectTimeout! < timeout
                  ? p.connectTimeout
                  : null,
              seal: p.seal,
              signing: p.signing,
              version: p.version,
            );
          watcher = c.watch(
            init.path,
            recursive: init.recursive,
            filter: init.filter,
          );
          sinceEcho
            ..reset()
            ..start();
          if (started) {
            init.replies.send([
              Smb2ChangeEvent(
                Smb2ChangeAction.overflow,
                changePath(init.path, ''),
              ),
            ]);
          }
          started = true;
          backoff = 1;
        }
        // Waits for the changes, the stop, or the next echo: no turn of
        // the loop while nothing happens.
        final untilEcho = commands.paused
            ? _pausedWait
            : init.echoInterval - sinceEcho.elapsed;
        final events = watcher!.nextOrWake(
          timeout: untilEcho > Duration.zero ? untilEcho : Duration.zero,
          wakeFd: init.wakeFd,
        );
        if (events.isNotEmpty) init.replies.send(events);
        abandoned = WakeChannel.isAbandoned(init.wakeFd);
        if (abandoned) {
          // A program that is ending ends this isolate now, and a callback
          // from libsmb2 would then abort it: none is made meanwhile.
          await Future<void>.delayed(const Duration(seconds: 1));
          break;
        }
        await commands.heed();
        if (commands.stop) break;
        if (commands.check ||
            (!commands.paused && sinceEcho.elapsed >= init.echoInterval)) {
          client!.echo();
          commands.check = false;
          sinceEcho.reset();
        }
      } on Smb2Exception catch (e) {
        drop();
        if (!started || !e.isNetworkFailure) {
          init.replies.send(Failure(-1, e));
          return;
        }
        final waited = Stopwatch()..start();
        final wait = Duration(seconds: backoff);
        backoff = backoff >= 32 ? 32 : backoff * 2;
        await commands.heed();
        while (!commands.stop &&
            !commands.check &&
            (commands.paused || waited.elapsed < wait)) {
          await (commands.paused
              ? commands.next()
              : commands.next(wait - waited.elapsed));
        }
        // Back to the first of the intervals, should it fail again.
        if (commands.check) backoff = 1;
        commands.check = false;
        abandoned = WakeChannel.isAbandoned(init.wakeFd);
        if (abandoned) break;
      }
    }
  } catch (e) {
    init.replies.send(
      Failure(
        -1,
        Smb2Exception('The watch failed: $e', path: init.path, cause: e),
      ),
    );
  } finally {
    drop();
    commands.port.close();
    if (abandoned || WakeChannel.isAbandoned(init.wakeFd)) {
      WakeChannel.closeAbandoned(init.wakeFd);
    }
  }
}

/// What the pool asks of a watch, as its [WatchCommand]s come.
final class _Commands {
  final WatchInit init;
  final ReceivePort port = ReceivePort();
  bool stop = false;
  bool paused;

  /// Whether the line is to be tried now; the watch clears it.
  bool check = false;
  int _received = 0;
  Completer<void>? _next;

  _Commands(this.init) : paused = init.paused {
    port.listen((command) {
      _received++;
      switch (command! as WatchCommand) {
        case WatchCommand.stop:
          stop = true;
        case WatchCommand.pause:
          paused = true;
        case WatchCommand.check:
          paused = false;
          check = true;
      }
      _next?.complete();
      _next = null;
    });
  }

  /// Completes with the next command, after [limit] at most.
  Future<void> next([Duration? limit]) {
    final arrives = (_next ??= Completer<void>()).future;
    return limit == null ? arrives : arrives.timeout(limit, onTimeout: () {});
  }

  /// Lets in the commands whose signal ended the wait.
  Future<void> heed() async {
    final signalled = WakeChannel.readTokens(init.wakeFd).fold(0, max);
    do {
      await Future<void>.delayed(Duration.zero);
    } while (_received < signalled);
  }
}
