// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Server-side copies through a pool: the data stays on the server.
part of 'pool.dart';

/// Bytes one server-side copy request moves: the 16 MiB a single
/// FSCTL_SRV_COPYCHUNK_WRITE may carry on Windows and Samba, so progress
/// and cancellation come between requests of a few tens of milliseconds.
const int _serverCopyBatch = 16 * 1024 * 1024;

/// The server-side copies of [Smb2Pool].
mixin _PoolServerCopy on _PoolCore, _PoolCalls {
  /// Set once the server refused a server-side copy: the copies of this
  /// pool go through this machine from then on.
  bool _serverCopyRefused = false;

  /// Set once the server made a copy: what it refuses from then on is about
  /// the files.
  bool _serverCopies = false;

  /// Whether the server refused a server-side copy, for tests.
  @internal
  bool get serverCopyRefusedForTest => _serverCopyRefused;

  /// Copies [source] into the new temporary file [part] on the server, one
  /// request per [_serverCopyBatch], and returns the bytes copied; or null,
  /// with [part] left empty, when the server does not copy on its side.
  ///
  /// Both files are opened on one worker, as a resume key names the source
  /// only to the connection that asked for it. [onProgress] gets the bytes
  /// copied and the size of [source] after each request.
  Future<int?> _serverCopy(
    String source,
    String part, {
    void Function(int copied, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) async {
    if (_serverCopyRefused) return null;
    final (from, to, size) = await _dispatch(
      OpenCopy(source, part),
      (slot, (Opened, Opened) opened) => (
        Smb2PoolHandleInternal.create(
          _self,
          slot,
          opened.$1,
          source,
          writable: false,
        ),
        Smb2PoolHandleInternal.create(
          _self,
          slot,
          opened.$2,
          part,
          writable: true,
          temporary: true,
        ),
        opened.$1.size,
      ),
      path: source,
      cancelToken: cancelToken,
    );
    var done = 0;
    try {
      while (done < size) {
        cancelToken?.throwIfCancelled(path: source);
        final at = done;
        final n = await _onPair(
          from,
          to,
          (s, t) => CopyChunks(s, t, at, min(_serverCopyBatch, size - at)),
          cancelToken,
        );
        Smb2Pool.debugServerCopies++;
        _serverCopies = true;
        done += n;
        onProgress?.call(done, size);
      }
    } on Smb2Exception catch (e) {
      _closeLater(from);
      _closeLater(to);
      if (done == 0 && _refusesCopy(e)) {
        // Remembered for the pool only when it is the server's answer to
        // any copy; a status about this file (a range past a file that
        // shrank, a file deleted) falls back for this one alone.
        if (_refusesEveryCopy(e)) _serverCopyRefused = true;
        return null;
      }
      rethrow;
    } catch (_) {
      _closeLater(from);
      _closeLater(to);
      rethrow;
    }
    await Future.wait([closeHandle(from), _closeWritten(to)]);
    return done;
  }

  /// Whether [e] refuses every copy on this server, not only this one:
  /// the ioctl is not there, or the exact ACCESS_DENIED or
  /// INVALID_PARAMETER the server answers it with, where several other
  /// statuses map to the same types.
  static bool _refusesEveryCopy(Smb2Exception e) =>
      e.type == Smb2ErrorType.notSupported ||
      e.ntStatus == 0xC0000022 ||
      e.ntStatus == 0xC000000D;

  /// Whether [e], the failure of a first copy request, is the server not
  /// copying on its side: no FSCTL_SRV_COPYCHUNK_WRITE (NOT_SUPPORTED,
  /// INVALID_DEVICE_REQUEST), the ioctl refused for the share
  /// (ACCESS_DENIED: both files are open already) or chunks it takes in no
  /// size (INVALID_PARAMETER without limits).
  static bool _refusesCopy(Smb2Exception e) => switch (e.type) {
    Smb2ErrorType.notSupported ||
    Smb2ErrorType.accessDenied ||
    Smb2ErrorType.invalidParam => true,
    _ => false,
  };

  /// Runs [request] with the ids of [a] and [b], two handles of one slot,
  /// on its worker, as [_onHandle] runs a request on one: both are opened
  /// again when the worker was replaced, and the request is repeated once
  /// after a network failure.
  Future<T> _onPair<T>(
    Smb2PoolHandle a,
    Smb2PoolHandle b,
    Request<T> Function(int a, int b) request,
    Smb2CancelToken? cancelToken,
  ) => _counted(() => _onPairNow(a, b, request, cancelToken));

  Future<T> _onPairNow<T>(
    Smb2PoolHandle a,
    Smb2PoolHandle b,
    Request<T> Function(int a, int b) request,
    Smb2CancelToken? cancelToken,
  ) async {
    assert(identical(a.slot, b.slot), 'both handles on one worker');
    final path = b.path;
    _ensureOpen(path);
    _ensureHandleOpen(a);
    _ensureHandleOpen(b);
    cancelToken?.throwIfCancelled(path: path);
    final reconnecting = b.slot.reconnecting;
    if (reconnecting != null) {
      await _orCancel(reconnecting.then(_workerOf), cancelToken, path);
      _ensureOpen(path);
    }
    Future<void> current() async {
      if (a.isStale) await _reopen(a, cancelToken);
      if (b.isStale) await _reopen(b, cancelToken);
      _ensureCurrent(a);
      _ensureCurrent(b);
    }

    await current();
    final worker = b.slot.worker;
    try {
      return await worker.call(
        request(a.id, b.id),
        cancelToken: cancelToken,
        path: path,
      );
    } on Smb2Exception catch (e) {
      if (!e.isNetworkFailure || _closed || a.isClosed || b.isClosed) rethrow;
      await _orCancel(_reconnect(b.slot, worker), cancelToken, path);
      cancelToken?.throwIfCancelled(path: path);
      await current();
      final fresh = b.slot.worker;
      return _again(
        b.slot,
        fresh,
        fresh.call(request(a.id, b.id), cancelToken: cancelToken, path: path),
      );
    }
  }
}
