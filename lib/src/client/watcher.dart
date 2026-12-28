// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// [Smb2Watcher], and the reply of a CHANGE_NOTIFY that failed.
part of '../smb2_client.dart';

/// STATUS_NOTIFY_ENUM_DIR: more changes than the reply could hold.
const int _statusNotifyEnumDir = 0x0000010C;

/// A watch on a directory, from [Smb2Client.watch].
///
/// Pull its changes with [next], on the isolate of its client, and [close]
/// it when done. [Smb2Pool.watch] runs one in an isolate of its own and
/// delivers its changes as a stream.
///
/// {@category Synchronous client}
final class Smb2Watcher {
  final Smb2Client _client;
  final int _id;
  Pointer<smb2fh> _fh;
  final int _flags;
  final int _filter;
  final List<Smb2ChangeEvent> _events = [];
  Smb2Exception? _failure;

  /// The polls in a row that failed (one that keeps failing would spin
  /// forever; a signal's EINTR is not counted, see `pollSocket`).
  int _pollFailures = 0;

  /// The share-relative path of the watched directory.
  final String path;

  Smb2Watcher._(
    this._client,
    this._id,
    this._fh,
    this.path,
    this._flags,
    this._filter,
  );

  String get _base => changePath(path, '');

  /// Whether [close] was called, or the watch failed.
  bool get isClosed => _fh == nullptr;

  /// The changes reported since the last call, in the order the server
  /// sent them; when there are none yet, waits for the next ones.
  ///
  /// With a [timeout] it waits at most that long and returns an empty list
  /// when nothing changed; without one it waits until something does. The
  /// wait does not count against the client's request timeout. Even
  /// [Duration.zero] reads what the socket holds already.
  ///
  /// Throws the failure that ended the watch (the directory was removed,
  /// the connection was lost: [Smb2Exception.isNetworkFailure]) once the
  /// changes before it are returned; the watcher is closed then. Throws
  /// [Smb2ErrorType.state] once closed.
  List<Smb2ChangeEvent> next({Duration? timeout}) =>
      nextOrWake(timeout: timeout);

  /// [next], which also returns, with no changes, once [wakeFd] is
  /// readable (polled for [WakeChannel.pollEvents]; it is not drained).
  @internal
  List<Smb2ChangeEvent> nextOrWake({Duration? timeout, int? wakeFd}) {
    final clock = Stopwatch()..start();
    var last = false;
    while (true) {
      if (_events.isNotEmpty) {
        final out = List<Smb2ChangeEvent>.of(_events);
        _events.clear();
        return out;
      }
      final error = _failure;
      if (error != null) {
        close();
        throw error;
      }
      if (isClosed) {
        throw Smb2Exception(
          'The watcher is closed',
          type: Smb2ErrorType.state,
          path: path,
        );
      }
      if (last) return const [];
      _client._ensureConnected();
      var wait = -1;
      if (timeout != null) {
        final left = timeout - clock.elapsed;
        // One more pass once the time is up, which does not wait.
        if (left <= Duration.zero) {
          wait = 0;
          last = true;
        } else {
          wait = left.inMilliseconds + (left.inMicroseconds % 1000 > 0 ? 1 : 0);
        }
      }
      final ctx = _client._ctx;
      final int revents;
      if (wakeFd == null) {
        final polled = pollSocket(smb2GetFd(ctx), smb2_which_events(ctx), wait);
        _pollFailed(polled < 0);
        revents = polled < 0 ? 0 : polled;
      } else {
        final polled = pollSocketAndWake(
          smb2GetFd(ctx),
          smb2_which_events(ctx),
          wakeFd,
          WakeChannel.pollEvents,
          wait,
        );
        _pollFailed(polled.failed);
        if (polled.woke) {
          // The program may be ending: a callback of libsmb2 would abort it.
          if (WakeChannel.isAbandoned(wakeFd)) return const [];
          last = true;
        }
        revents = polled.revents;
      }
      if (revents > 0 && smb2_service(ctx, revents) < 0) {
        final e = _error(ctx, 'Watch failed', path: path);
        _failure = e.isNetworkFailure
            ? e
            : Smb2Exception(
                e.message,
                type: Smb2ErrorType.connection,
                path: path,
              );
      }
    }
  }

  /// Counts a poll that [failed]; after 100 in a row the watch fails with
  /// a [Smb2ErrorType.connection] error, reported by [next] as any other.
  void _pollFailed(bool failed) {
    if (!failed) {
      _pollFailures = 0;
      return;
    }
    if (++_pollFailures > 100) {
      _failure ??= Smb2Exception(
        'Poll failed',
        type: Smb2ErrorType.connection,
        path: path,
      );
    }
  }

  /// Stops the watch and closes the directory. Closing it again does
  /// nothing.
  void close() {
    if (isClosed) return;
    final fh = _fh;
    _fh = nullptr;
    _client._watchers.remove(_id);
    // The server ends the pending CHANGE_NOTIFY with NOTIFY_CLEANUP when
    // the directory closes; its callback finds no watcher and drops it.
    if (_client._ctx != nullptr) smb2_close(_client._ctx, fh);
  }
}

/// The exception for a CHANGE_NOTIFY that failed with [status]: a negative
/// errno, with the NT status of the reply recorded on [ctx] (a lost
/// connection when libsmb2 ended the request itself), or an NT status
/// libsmb2 passes on as it is (NOTIFY_CLEANUP).
Smb2Exception _notifyError(Pointer<smb2_context> ctx, int status, String path) {
  if (status < 0) return _replyError(ctx, 'Watch failed', status, path);
  final nt = status & 0xFFFFFFFF;
  final errno = nterror_to_errno(nt);
  final type = Smb2ErrorType.fromNtStatus(nt);
  return Smb2Exception(
    'Watch failed: ${_string(nterror_to_str(nt))}',
    type: type == Smb2ErrorType.unknown && nt == 0
        ? Smb2ErrorType.connection
        : type,
    ntStatus: nt == 0 ? null : nt,
    errno: errno > 0 ? errno : null,
    path: path,
  );
}
