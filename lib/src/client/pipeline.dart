// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// [Smb2Pipeline]: libsmb2's async calls on a connected client, for the
/// pipelined workers of the pool.
part of '../smb2_client.dart';

/// The async calls of a connected [Smb2Client], with the event loop that
/// completes them: several requests in flight on one connection.
///
/// The client's sync calls go on meanwhile: libsmb2's sync wait serves the
/// socket for every request, so the callbacks of these calls may run inside
/// any of them, on this isolate's thread. A callback must not make a sync
/// call; it may queue async ones.
///
/// What a call is given (a read's buffer, the handle it reads) must outlive
/// its callback, which libsmb2 always calls once: with the result, a
/// timeout, or a shutdown when the connection fails or the client
/// disconnects. Nothing is read into a buffer after its callback. A handle
/// must not be closed while a read of it is in flight: the reply writes
/// to the handle.
///
/// Once a client has a pipeline, only [Smb2Client.disconnect] frees its
/// connection (as after [Smb2Client.watch]): the context holds callbacks
/// that are Dart code, which the end of the isolate cannot run.
@internal
final class Smb2Pipeline {
  final Smb2Client _client;
  late final NativeCallable<Smb2CommandCb> _callback;
  final Map<int, void Function(Pointer<smb2_context>, int)> _waiting = {};
  int _next = 1;
  int _pollFailures = 0;

  Smb2Pipeline._(this._client) {
    _callback = NativeCallable<Smb2CommandCb>.isolateLocal(_onReply)
      ..keepIsolateAlive = false;
  }

  /// The pipeline of [client], made by the first call.
  factory Smb2Pipeline.of(Smb2Client client) {
    client._ensureConnected();
    final existing = client._pipeline;
    if (existing != null) return existing;
    // As in watch(): destroying the context after the isolate exits would
    // call back into Dart that can no longer run; it is only closed.
    client._holdDartCallbacks();
    return client._pipeline = Smb2Pipeline._(client);
  }

  /// Requests queued whose callback has not run yet.
  int get pending => _waiting.length;

  /// The largest read the server accepts in one request; 0 when it did not
  /// say.
  int get maxReadSize => smb2_get_max_read_size(_client._ctx);

  void _onReply(
    Pointer<smb2_context> ctx,
    int status,
    Pointer<Void> data,
    Pointer<Void> id,
  ) {
    final done = _waiting.remove(id.address);
    if (done == null) return;
    // An exception may not leave a native callback: it would end the
    // isolate. The completions catch their own; this is the last guard.
    try {
      done(ctx, status);
    } catch (_) {}
  }

  int _register(void Function(Pointer<smb2_context>, int) done) {
    final id = _next++;
    _waiting[id] = done;
    return id;
  }

  /// Queues a read of [count] bytes of [handle] at [offset] into [buf].
  /// [done] gets the bytes read, which may be fewer than [count] before the
  /// end of the file (libsmb2 sizes a request to the credits it holds) and
  /// are 0 at the end, or the failure.
  ///
  /// Throws when the read cannot be queued; [done] is never called then.
  /// [done] may run before this returns.
  void read(
    Smb2Handle handle,
    Pointer<Uint8> buf,
    int count,
    int offset,
    void Function(int n, Smb2Exception? error) done,
  ) {
    final fh = _client._live(handle);
    final id = _register((ctx, status) {
      if (status < 0) {
        done(0, _replyError(ctx, 'Read failed', status, handle.path));
      } else if (status > count) {
        done(0, _overrun('Read', status, count, handle.path));
      } else {
        done(status, null);
      }
    });
    final rc = smb2_pread_async(
      _client._ctx,
      fh,
      buf,
      count,
      offset,
      _callback.nativeFunction,
      Pointer<Void>.fromAddress(id),
    );
    if (rc < 0) {
      _waiting.remove(id);
      throw _error(_client._ctx, 'Read failed', rc: rc, path: handle.path);
    }
  }

  /// Queues the stat of [path]; [done] gets it or the failure. Throws when
  /// it cannot be queued, and [done] is never called then.
  void stat(String path, void Function(Smb2Stat?, Smb2Exception?) done) {
    _client._ensureConnected();
    final st = calloc<smb2_stat_64>();
    _queue(
      path,
      (ctx, status) {
        try {
          status < 0
              ? done(null, _replyError(ctx, 'Stat failed', status, path))
              : done(_stat(st.ref), null);
        } finally {
          calloc.free(st);
        }
      },
      (name, id) => smb2_stat_async(
        _client._ctx,
        name,
        st,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      () => calloc.free(st),
      'Stat failed',
    );
  }

  /// Queues the space statistics of [path], as [Smb2Client.statvfs].
  void statvfs(String path, void Function(Smb2StatVfs?, Smb2Exception?) done) {
    _client._ensureConnected();
    final out = calloc<Smb2StatVfsNative>();
    _queue(
      path,
      (ctx, status) {
        try {
          if (status < 0) {
            done(null, _replyError(ctx, 'Statvfs failed', status, path));
            return;
          }
          final s = out.ref;
          done(
            Smb2StatVfs(
              blockSize: s.f_bsize,
              fragmentSize: s.f_frsize,
              totalBlocks: s.f_blocks,
              freeBlocks: s.f_bfree,
              availableBlocks: s.f_bavail,
              maxNameLength: s.f_namemax,
            ),
            null,
          );
        } finally {
          calloc.free(out);
        }
      },
      (name, id) => smb2_statvfs_async(
        _client._ctx,
        name,
        out,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      () => calloc.free(out),
      'Statvfs failed',
    );
  }

  /// Queues an echo; [done] gets null or the failure.
  void echo(void Function(Smb2Exception?) done) {
    _client._ensureConnected();
    final id = _register((ctx, status) {
      done(status < 0 ? _replyError(ctx, 'Echo failed', status, null) : null);
    });
    final rc = smb2_echo_async(
      _client._ctx,
      _callback.nativeFunction,
      Pointer<Void>.fromAddress(id),
    );
    if (rc < 0) {
      _waiting.remove(id);
      throw _error(_client._ctx, 'Echo failed', rc: rc);
    }
  }

  void _queue(
    String path,
    void Function(Pointer<smb2_context>, int) done,
    int Function(Pointer<Char> name, int id) send,
    void Function() release,
    String what,
  ) {
    final int rc;
    final int id;
    try {
      (rc, id) = using((arena) {
        // libsmb2 encodes the name into the request as it queues it.
        final name = _path(path, arena);
        final id = _register(done);
        return (send(name, id), id);
      });
    } catch (_) {
      release();
      rethrow;
    }
    if (rc < 0) {
      // Not queued: the callback never runs, unless it already has.
      if (_waiting.remove(id) != null) release();
      throw _error(_client._ctx, what, rc: rc, path: path);
    }
  }

  /// Waits up to [timeoutMs] milliseconds for the socket or for [wakeFd]
  /// (polled for [wakeEvents]), then lets libsmb2 serve the socket and
  /// expire the requests past their timeout, which runs the callbacks of
  /// what completed. Returns whether [wakeFd] fired; it is not drained.
  ///
  /// Throws a [Smb2ErrorType.connection] error when the connection fails:
  /// the requests in flight are left to libsmb2, whose callbacks run with a
  /// shutdown at the latest when the client disconnects.
  bool service(int wakeFd, int wakeEvents, int timeoutMs) {
    _client._ensureConnected();
    final ctx = _client._ctx;
    final polled = pollSocketAndWake(
      smb2_get_fd(ctx),
      smb2_which_events(ctx),
      wakeFd,
      wakeEvents,
      timeoutMs,
    );
    if (polled.failed) {
      // A poll that keeps failing at once would spin until the requests
      // time out (a signal's EINTR is no failure, see pollSocketAndWake).
      if (++_pollFailures > 100) {
        _drop(ctx);
        throw const Smb2Exception(
          'Poll failed',
          type: Smb2ErrorType.connection,
        );
      }
    } else {
      _pollFailures = 0;
    }
    // With no events this only expires the requests past their timeout.
    if (smb2_service(ctx, polled.revents) < 0) {
      final e = _error(ctx, 'smb2_service failed');
      _drop(ctx);
      throw e.isNetworkFailure
          ? e
          : Smb2Exception(e.message, type: Smb2ErrorType.connection);
    }
    return polled.woke;
  }

  /// Closes the socket of a connection that failed under the event loop.
  /// smb2_service() leaves it open after a reply it could not parse, sign
  /// or decrypt, and the replies of the reads that just failed could still
  /// land in buffers their callers took back. Closed, nothing arrives: the
  /// next sync call fails at once and completes what is queued, with a
  /// shutdown that writes no buffer.
  void _drop(Pointer<smb2_context> ctx) => smb2_close_context(ctx);

  /// After the context is gone, whose destruction ran the last callbacks.
  void _close() {
    _waiting.clear();
    _callback.close();
  }
}

/// The failure an async callback reports with [status], a negative errno.
/// The context's NT status is the reply's: libsmb2 sets it before the
/// callback. A shutdown (the connection failed, or the context went away)
/// is a lost connection.
Smb2Exception _replyError(
  Pointer<smb2_context> ctx,
  String what,
  int status,
  String? path,
) {
  if (smb2_get_nterror(ctx) & 0xFFFFFFFF == _statusShutdown) {
    return Smb2Exception(
      '$what: the connection was lost',
      type: Smb2ErrorType.connection,
      path: path,
    );
  }
  return _error(ctx, what, rc: status, path: path);
}

/// SMB2_STATUS_SHUTDOWN, libsmb2's own status for a request it ends
/// because the connection or the context is going away.
const int _statusShutdown = 0xFFFFFFFF;
