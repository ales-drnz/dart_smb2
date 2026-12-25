// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The stream of a watch on a pool, fed by the isolate of watch.dart.
part of 'pool.dart';

/// How the pool steers a watch in progress.
final class _WatchControl {
  /// Ends the watch; completes once its isolate has exited.
  final Future<void> Function() stop;
  final void Function(WatchCommand command) _tell;

  _WatchControl(this.stop, this._tell);

  /// See [WatchCommand.pause].
  void pause() => _tell(WatchCommand.pause);

  /// See [WatchCommand.check].
  void check() => _tell(WatchCommand.check);
}

/// The commands of a watch on their way to its isolate.
final class _CommandLine {
  /// Where they go; null until the isolate sends its port.
  SendPort? _to;

  /// Signalled after each command, so the isolate's wait ends; closed once
  /// the isolate has exited.
  WakeChannel? wake;

  /// Those given before the port came, and how many were sent.
  final List<WatchCommand> _early = [];
  int _sent = 0;

  void tell(WatchCommand command) {
    final to = _to;
    if (to == null) {
      _early.add(command);
      return;
    }
    to.send(command);
    wake?.signalToken(++_sent);
  }

  void open(SendPort to) {
    _to = to;
    _early.forEach(tell);
    _early.clear();
  }
}

/// [Smb2Pool.watch].
mixin _PoolWatch on _PoolCore {
  /// Watches the directory [path] for changes, and with [recursive]
  /// everything below it, as a stream of [Smb2ChangeEvent]s.
  ///
  /// [filter] is a mask of [Smb2ChangeFilter] bits. The watch has a
  /// connection of its own, in an isolate of its own, so it takes no
  /// worker. After a network failure it reconnects, 1 to 32 seconds apart,
  /// and sends a [Smb2ChangeAction.overflow] event, since changes may have
  /// been missed: list the directory again then. Any other failure (the
  /// directory was removed, the server refuses the watch) ends the stream
  /// with an error, and so does [cancelToken], with a
  /// [Smb2ErrorType.cancelled] one. Cancelling the subscription, or
  /// [Smb2Pool.disconnect], ends the watch.
  ///
  /// [Smb2Pool.pauseChecks] keeps the watch from sending anything on its
  /// own, and [Smb2Pool.checkConnections] has it check its connection, or
  /// try to reconnect, at once.
  ///
  /// A paused subscription, as `await for` and [StreamIterator] make
  /// between events, keeps the changes that arrive meanwhile in memory, as
  /// any stream does. Do not leave one paused for long on a busy directory:
  /// cancel it, and watch again when needed.
  ///
  /// Ending the watch waits for its connection to finish the request in
  /// flight and log off. The watch's requests time out after 5 seconds (or
  /// the pool's timeout, when shorter), so when the server stops answering
  /// this takes up to about 15 seconds; the isolate is never killed in a
  /// native call.
  ///
  /// The directory can still be renamed, and stays watched with its events
  /// under the old path, or removed, which ends the stream with
  /// [Smb2ErrorType.notFound]. The changes the pool's own calls make are
  /// reported like anyone else's.
  ///
  /// ```dart
  /// final sub = pool.watch('Inbox').listen((e) {
  ///   if (e.action == Smb2ChangeAction.overflow) refresh();
  ///   else print('${e.action.name} ${e.path}');
  /// });
  /// ```
  Stream<Smb2ChangeEvent> watch(
    String path, {
    bool recursive = false,
    int filter = Smb2ChangeFilter.defaults,
    Smb2CancelToken? cancelToken,
  }) {
    late final StreamController<Smb2ChangeEvent> controller;
    RawReceivePort? port;
    final commands = _CommandLine();
    var stopping = false;
    final exited = Completer<void>();
    var unlink = _noop;

    void finish([Object? error]) {
      unlink();
      if (controller.isClosed) return;
      if (error != null) controller.addError(error);
      unawaited(controller.close());
    }

    late final _WatchControl control;

    void gone() {
      port?.close();
      commands.wake?.close();
      _watches.remove(control);
      if (!exited.isCompleted) exited.complete();
    }

    // The isolate is never killed: one killed in a native call crashes the
    // VM when libsmb2 then calls the notify callback. It stops at its next
    // turn of the loop, once it has the stop message; until then the port
    // stays open, so a stop sent before its SendPort arrived still reaches
    // it.
    control = _WatchControl(() async {
      if (!stopping) {
        stopping = true;
        _watches.remove(control);
        if (port == null) gone();
        commands.tell(WatchCommand.stop);
      }
      await exited.future;
      finish();
    }, commands.tell);

    controller = StreamController<Smb2ChangeEvent>(
      onListen: () async {
        if (_watchRefusal(path, filter) case final refusal?) {
          finish(refusal);
          return;
        }
        if (cancelToken != null) {
          if (cancelToken.isCancelled) {
            finish(cancelToken.cancelledException(path: path));
            return;
          }
          unlink = cancelToken.register(() {
            finish(cancelToken.cancelledException(path: path));
            unawaited(control.stop());
          });
        }
        final (channel, refused) = _openWake(path);
        if (channel == null) {
          finish(refused);
          return;
        }
        commands.wake = channel;
        _watches.add(control);
        port = RawReceivePort((Object? m) {
          switch (m) {
            case SendPort():
              commands.open(m);
            case List<Smb2ChangeEvent>():
              if (!controller.isClosed) m.forEach(controller.add);
            case Failure():
              finish(m.toException());
            case null:
              // onExit.
              gone();
              finish();
            case List<Object?>(:final first):
              // onError: [error, stack]; onExit follows.
              finish(
                Smb2Exception(
                  'The watch isolate failed: $first',
                  type: Smb2ErrorType.connection,
                  path: path,
                  cause: first,
                ),
              );
          }
        }, 'dart_smb2 watch');
        final failed = await _spawnWatch(
          WatchInit(
            port!.sendPort,
            _params,
            path: path,
            recursive: recursive,
            filter: filter,
            wakeFd: channel.readFd,
            paused: _paused,
          ),
        );
        if (failed != null) {
          gone();
          finish(failed);
        }
      },
      onCancel: control.stop,
    );
    return controller.stream;
  }

  /// The wake-up channel of a watch of [path], or why it cannot be made.
  static (WakeChannel?, Smb2Exception?) _openWake(String path) {
    try {
      return (WakeChannel.open(), null);
    } catch (e) {
      return (
        null,
        Smb2Exception(
          'Cannot make the wake-up channel of a watch: $e',
          type: Smb2ErrorType.state,
          path: path,
          cause: e,
        ),
      );
    }
  }

  /// Spawns the isolate of the watch [init] describes, its exit and its
  /// errors sent to the watch's port too; the reason it could not, or
  /// null.
  static Future<Smb2Exception?> _spawnWatch(WatchInit init) async {
    try {
      await Isolate.spawn(
        watchMain,
        init,
        onExit: init.replies,
        onError: init.replies,
        debugName: 'dart_smb2 watch',
      );
      return null;
    } catch (e) {
      return Smb2Exception(
        'Cannot spawn the watch isolate: $e',
        type: Smb2ErrorType.state,
        path: init.path,
        cause: e,
      );
    }
  }

  /// Why a watch of [path] with [filter] cannot start; null when it can.
  Smb2Exception? _watchRefusal(String path, int filter) {
    if (_ending) {
      return Smb2Exception(
        'The pool is closed',
        type: Smb2ErrorType.state,
        path: path,
      );
    }
    if (filter <= 0 || filter > Smb2ChangeFilter.all) {
      return Smb2Exception(
        'filter must be a mask of Smb2ChangeFilter bits',
        type: Smb2ErrorType.invalidParam,
        path: path,
      );
    }
    return null;
  }
}
