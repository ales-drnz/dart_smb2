// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The calls of a pool that are one request to a worker, and its handles.
part of 'pool.dart';

/// The single-request calls and the handles of [Smb2Pool].
mixin _PoolCalls on _PoolCore {
  /// Lists the entries of the directory at [path] (`''` for the share
  /// root), without `.` and `..`.
  Future<List<Smb2DirEntry>> listDirectory(
    String path, {
    Smb2CancelToken? cancelToken,
  }) => _run(ListDirectory(path), path: path, cancelToken: cancelToken);

  /// The metadata of [path].
  Future<Smb2Stat> stat(String path, {Smb2CancelToken? cancelToken}) =>
      _run(Stat(path), path: path, cancelToken: cancelToken);

  /// The size of the file at [path], in bytes.
  Future<int> fileSize(String path, {Smb2CancelToken? cancelToken}) async =>
      (await stat(path, cancelToken: cancelToken)).size;

  /// Whether [path] exists. Throws on any failure other than a missing
  /// path.
  Future<bool> exists(String path, {Smb2CancelToken? cancelToken}) async {
    try {
      await stat(path, cancelToken: cancelToken);
      return true;
    } on Smb2Exception catch (e) {
      if (e.isNotFound) return false;
      rethrow;
    }
  }

  /// Space statistics of the share that holds [path] (`''` for the root).
  Future<Smb2StatVfs> statvfs(String path, {Smb2CancelToken? cancelToken}) =>
      _run(StatVfs(path), path: path, cancelToken: cancelToken);

  /// The target of the symbolic link at [path].
  Future<String> readlink(String path, {Smb2CancelToken? cancelToken}) =>
      _run(Readlink(path), path: path, cancelToken: cancelToken);

  /// Sends a keepalive echo on one worker. Completes when the server
  /// answers on its connection, reconnecting it first when it is lost. The
  /// echo checks the connection, not the logon.
  Future<void> echo({Smb2CancelToken? cancelToken}) =>
      _run<void>(const Echo(), cancelToken: cancelToken);

  /// Checks every connection now, and reconnects the ones that are lost:
  /// for an app back in the foreground, or a device that changed network,
  /// so that the next call does not find a dead line. Also ends a
  /// [pauseChecks].
  ///
  /// Each idle worker sends an echo that gives up after 5 seconds (or the
  /// pool's `timeout`, when shorter), and one that could not reconnect
  /// tries again at once instead of at its next retry, also when it was
  /// trying already and fails; a login the server
  /// refused is not tried again before its five minutes. A worker that is
  /// reading and has had no answer for 5 seconds is checked too, and its
  /// reads are sent again: on the same connection when that is only slow.
  /// One in the middle of a change to the share is left to it. The watches
  /// check their connections as well, but are not waited for.
  ///
  /// Completes with whether every worker has a connection, once each has
  /// answered or its reconnect has ended; the ones that never got in
  /// ([Smb2Pool.connect]) do not count. A connection that cannot be made
  /// is no error; a closed pool is.
  Future<bool> checkConnections({Smb2CancelToken? cancelToken}) async {
    _ensureOpen(null);
    cancelToken?.throwIfCancelled();
    if (_paused) {
      _paused = false;
      _chunks.resting = false;
      _startIdleChecks();
    }
    for (final watch in _watches) {
      watch.check();
    }
    await _orCancel(_restoreAll(), cancelToken, null);
    _ensureStillOpen(null);
    return _anyUsable && _slots.every((s) => s.worker.isUsable || !s.joined);
  }

  /// Stops what the pool does on its own while nobody calls it, until
  /// [checkConnections]: the echoes of `idleCheck` on a timer, the retries of
  /// a worker that could not reconnect, and the echoes and retries of the
  /// watches. For an app that goes to the background: the memory kept for the
  /// next transfer is freed too, once those under way are over. The
  /// connections stay open, and calls work as before, with their check of an
  /// idle line and their reconnects. Only a login the server refused is still
  /// tried once every five minutes. Does nothing on a closed pool.
  void pauseChecks() {
    if (_ending) return;
    _paused = true;
    _stopChecks();
    _chunks.resting = true;
    for (final watch in _watches) {
      watch.pause();
    }
  }

  /// Deletes the file [path]; a directory, or a link to one, fails with
  /// [Smb2ErrorType.isADirectory] (remove it with [Smb2Pool.rmdir]).
  ///
  /// After a network failure the pool reconnects and looks: the call
  /// succeeds when [path] is gone, and is repeated once when it is still
  /// there.
  Future<void> deleteFile(String path, {Smb2CancelToken? cancelToken}) =>
      _verified(
        DeleteFile(path),
        path: path,
        done: () async => _absent(path, cancelToken),
        cancelToken: cancelToken,
      );

  /// Renames or moves [oldPath] to [newPath].
  ///
  /// After a network failure the pool reconnects and looks: the call
  /// succeeds when [oldPath] is gone and [newPath] is there, and is
  /// repeated once when [oldPath] is there and [newPath] is not (or, with
  /// [overwrite], when both are). Otherwise, and for a rename that only
  /// changes the case of a name, the failure reaches the caller.
  ///
  /// When [newPath] exists the rename fails with
  /// [Smb2ErrorType.alreadyExists], unless [overwrite] is set: then a file
  /// at [newPath] is replaced in the same step, with no moment without one.
  /// A directory at [newPath], or a file another client holds open, is not
  /// replaced even then; see [Smb2Client.rename].
  Future<void> rename(
    String oldPath,
    String newPath, {
    bool overwrite = false,
    Smb2CancelToken? cancelToken,
  }) => _rename(Rename(oldPath, newPath, overwrite: overwrite), cancelToken);

  Future<void> _rename(Rename request, Smb2CancelToken? cancelToken) =>
      _verified(
        request,
        path: request.oldPath,
        done: () async {
          final Rename(:oldPath, :newPath, :overwrite) = request;
          if (pathKey(oldPath) == pathKey(newPath)) return null;
          final oldThere = await exists(oldPath, cancelToken: cancelToken);
          final newThere = await exists(newPath, cancelToken: cancelToken);
          if (!oldThere && newThere) return true;
          if (oldThere && (!newThere || overwrite)) return false;
          return null;
        },
        cancelToken: cancelToken,
      );

  /// Runs [request], which changes the share and is not repeated blindly:
  /// after a network failure, once the slot has reconnected, [done] looks
  /// at the share. True: the server did it before the connection dropped,
  /// and the call succeeds. False: it did not, and the request is sent
  /// again, once. Null, or a look that fails: the failure reaches the
  /// caller, as it does at once when no worker is live to look with.
  Future<void> _verified(
    Request<void> request, {
    required String path,
    required Future<bool?> Function() done,
    Smb2CancelToken? cancelToken,
  }) async {
    try {
      await _run(
        request,
        path: path,
        idempotent: false,
        cancelToken: cancelToken,
      );
    } on Smb2Exception catch (e) {
      if (!e.isNetworkFailure || _closed) rethrow;
      // The slot's reconnect failed and no other worker is live: a look
      // would only reconnect again, and wait as long once more.
      if (!_anyUsable) rethrow;
      final bool? outcome;
      try {
        outcome = await done();
      } on Smb2Exception catch (look) {
        if (look.isCancelled) rethrow;
        throw e;
      }
      if (outcome == null) rethrow;
      if (outcome) return;
      await _run(
        request,
        path: path,
        idempotent: false,
        cancelToken: cancelToken,
      );
    }
  }

  /// Whether nothing is at [path]: true when it is missing, false when
  /// something is there.
  Future<bool> _absent(String path, Smb2CancelToken? cancelToken) async =>
      !await exists(path, cancelToken: cancelToken);

  /// Creates [newPath] as a hard link to the file [existingPath]; see
  /// [Smb2Client.link]. Not repeated after a network failure.
  Future<void> link(
    String existingPath,
    String newPath, {
    Smb2CancelToken? cancelToken,
  }) => _run(
    Link(existingPath, newPath),
    path: newPath,
    idempotent: false,
    cancelToken: cancelToken,
  );

  /// Creates a symbolic link at [linkPath] that points at [target]; see
  /// [Smb2Client.symlink]. Not repeated after a network failure.
  Future<void> symlink(
    String target,
    String linkPath, {
    bool directory = false,
    Smb2CancelToken? cancelToken,
  }) => _run(
    Symlink(target, linkPath, directory: directory),
    path: linkPath,
    idempotent: false,
    cancelToken: cancelToken,
  );

  /// Truncates (or extends with zeros) the file [path] to [length] bytes.
  Future<void> truncate(
    String path,
    int length, {
    Smb2CancelToken? cancelToken,
  }) => _run(Truncate(path, length), path: path, cancelToken: cancelToken);

  /// Sets the last-modified and/or last-accessed time of [path]; see
  /// [Smb2Client.setFileTimes].
  Future<void> setFileTimes(
    String path, {
    DateTime? modified,
    DateTime? accessed,
    Smb2CancelToken? cancelToken,
  }) => _run(
    SetFileTimes(
      path,
      modifiedUs: modified?.microsecondsSinceEpoch,
      accessedUs: accessed?.microsecondsSinceEpoch,
    ),
    path: path,
    cancelToken: cancelToken,
  );

  /// Reads the whole file at [path] into memory. For large files prefer
  /// [Smb2Pool.streamFile] or [Smb2Pool.downloadToFile].
  Future<Uint8List> readFile(String path, {Smb2CancelToken? cancelToken}) =>
      _run(ReadFile(path), path: path, cancelToken: cancelToken);

  /// Reads [length] bytes of [path] from [offset]: fewer only when the file
  /// ends first.
  Future<Uint8List> readFileRange(
    String path, {
    int offset = 0,
    required int length,
    Smb2CancelToken? cancelToken,
  }) => _run(
    ReadRange(path, offset, length),
    path: path,
    cancelToken: cancelToken,
  );

  /// Replaces the content of [path] with [data], creating the file if it
  /// does not exist.
  ///
  /// [data] is copied into a native buffer in the calling isolate, at
  /// memory speed; for large writes from the UI isolate prefer
  /// [Smb2Pool.streamWrite] with chunks of a few MiB.
  Future<void> writeFile(
    String path,
    Uint8List data, {
    Smb2CancelToken? cancelToken,
  }) => _withCopy(
    data,
    (buffer) => _run(
      WriteFile(path, data.length),
      buffer: buffer,
      path: path,
      cancelToken: cancelToken,
    ),
  );

  /// Writes [data] to [path] at [offset], creating the file if it does not
  /// exist. The rest of the file is left as it is. [data] is copied in the
  /// calling isolate, as for [writeFile].
  Future<void> writeFileRange(
    String path,
    Uint8List data, {
    int offset = 0,
    Smb2CancelToken? cancelToken,
  }) => _withCopy(
    data,
    (buffer) => _run(
      WriteRange(path, data.length, offset),
      buffer: buffer,
      path: path,
      cancelToken: cancelToken,
    ),
  );

  /// Opens [path] for reading on one worker. Read it with
  /// [Smb2PoolHandle.read], then [Smb2PoolHandle.close], or use
  /// [Smb2Pool.withFile]. The handle knows the size of the file
  /// ([Smb2PoolHandle.size]) from the reply to the open.
  Future<Smb2PoolHandle> openFile(
    String path, {
    Smb2CancelToken? cancelToken,
  }) async => (await openFileWithSize(path, cancelToken: cancelToken)).$1;

  /// Opens [path] for reading and returns its size with the handle.
  Future<(Smb2PoolHandle, int)> openFileWithSize(
    String path, {
    Smb2CancelToken? cancelToken,
  }) {
    return _dispatch<Opened, (Smb2PoolHandle, int)>(
      Open(path),
      (slot, file) => (
        Smb2PoolHandleInternal.create(_self, slot, file, path, writable: false),
        file.size,
      ),
      path: path,
      cancelToken: cancelToken,
    );
  }

  /// Opens [path] for reading with [length] bytes of it from [offset],
  /// which the open brings when one request carries their first part, and
  /// returns the handle, the bytes (fewer only when the file ends first)
  /// and the size of the file. With [shareDelete], other clients may delete
  /// or rename the file while it is open.
  Future<(Smb2PoolHandle, Uint8List, int)> _openRead(
    String path,
    int offset,
    int length, {
    bool shareDelete = false,
    Smb2CancelToken? cancelToken,
  }) {
    return _dispatch<(Opened, Uint8List), (Smb2PoolHandle, Uint8List, int)>(
      OpenRead(path, offset, length, shareDelete: shareDelete),
      (slot, opened) => (
        Smb2PoolHandleInternal.create(
          _self,
          slot,
          opened.$1,
          path,
          writable: false,
          shareDelete: shareDelete,
        ),
        opened.$2,
        opened.$1.size,
      ),
      path: path,
      cancelToken: cancelToken,
    );
  }

  /// Opens [path] for writing on one worker, creating it if it does not
  /// exist and emptying it first when [truncate] is set. Write with
  /// [writeToHandle], then [closeHandle].
  Future<Smb2PoolHandle> openFileWrite(
    String path, {
    bool truncate = false,
    Smb2CancelToken? cancelToken,
  }) => _openWrite(path, truncate: truncate, cancelToken: cancelToken);

  /// Opens [path] for writing. A [temporary] file is one the pool writes
  /// and then renames into place: it is opened so that it can be renamed or
  /// removed while a handle is open, which a handle the server keeps for a
  /// connection that died would otherwise refuse.
  Future<Smb2PoolHandle> _openWrite(
    String path, {
    required bool truncate,
    bool temporary = false,
    Smb2CancelToken? cancelToken,
  }) {
    return _dispatch<Opened, Smb2PoolHandle>(
      OpenWrite(path, truncate: truncate, temporary: temporary),
      (slot, file) => Smb2PoolHandleInternal.create(
        _self,
        slot,
        file,
        path,
        writable: true,
        temporary: temporary,
      ),
      path: path,
      cancelToken: cancelToken,
    );
  }

  /// Reads [length] bytes from [handle] at [offset]: fewer only when the
  /// file ends first.
  Future<Uint8List> readFromHandle(
    Smb2PoolHandle handle, {
    int offset = 0,
    required int length,
    Smb2CancelToken? cancelToken,
  }) => _onHandle(
    handle,
    (id) => ReadHandle(id, offset, length),
    cancelToken: cancelToken,
  );

  /// Writes [data] to [handle] at [offset]. [data] is copied in the calling
  /// isolate, as for [writeFile].
  Future<void> writeToHandle(
    Smb2PoolHandle handle,
    Uint8List data, {
    int offset = 0,
    Smb2CancelToken? cancelToken,
  }) => _withCopy(
    data,
    (buffer) => _onHandle(
      handle,
      (id) => WriteHandle(id, data.length, offset),
      buffer: buffer,
      cancelToken: cancelToken,
    ),
  );

  /// Flushes the writes on [handle] to the server's disk.
  Future<void> fsyncHandle(
    Smb2PoolHandle handle, {
    Smb2CancelToken? cancelToken,
  }) => _onHandle(handle, FsyncHandle.new, cancelToken: cancelToken);

  /// Truncates (or extends with zeros) the file of [handle] to [length]
  /// bytes.
  Future<void> ftruncateHandle(
    Smb2PoolHandle handle,
    int length, {
    Smb2CancelToken? cancelToken,
  }) => _onHandle(
    handle,
    (id) => FtruncateHandle(id, length),
    cancelToken: cancelToken,
  );

  /// Closes [handle], and completes once the server has closed the file, so
  /// a delete or rename of it can follow. Closing a closed handle does
  /// nothing, and a close that fails is not reported: the server drops the
  /// handle with the connection anyway.
  Future<void> closeHandle(Smb2PoolHandle handle) =>
      _close(handle, reports: false);

  /// Closes [handle], whose file the pool has written whole, and fails when
  /// the server says only now that it could not keep the data: a Samba
  /// share of a network disk finds it full when the file is closed.
  Future<void> _closeWritten(Smb2PoolHandle handle) =>
      _close(handle, reports: true);

  Future<void> _close(Smb2PoolHandle handle, {required bool reports}) async {
    final started = handle.markClosed();
    if (started == null) return;
    // The calls started before, still waiting to be sent (the check of the
    // worker's line), go first: none is, usually, and the close is sent
    // now, after the calls the caller made before it.
    final done = started.isEmpty
        ? _sendClose(handle, reports)
        : Future.wait(started).then((_) => _sendClose(handle, reports));
    _holdPath(handle.path, done.catchError((Object _) {}));
    await done;
    _noteClosed(handle.path);
  }

  /// Sends the close of [handle]'s file, if its worker still has it.
  ///
  /// After a long idle the worker's line is checked first, as before any
  /// call: when it is dead the file went with it, and there is nothing to
  /// wait for, neither the pool's timeout nor the reconnect.
  Future<void> _sendClose(Smb2PoolHandle handle, bool reports) {
    if (!_ending && !handle.isStale) {
      final check = _checkBeforeUse(handle.slot, null, handle.path);
      if (check != null) {
        return (handle.slot.echo ?? check).then(
          (_) => _closeNow(handle, reports),
        );
      }
    }
    return _closeNow(handle, reports);
  }

  Future<void> _closeNow(Smb2PoolHandle handle, bool reports) {
    final target = handle.closeTarget;
    if (target == null) return Future.value();
    final (worker, id) = target;
    return worker
        .call(CloseHandle(id, reports: reports, wrote: handle.writable))
        // The worker is gone or reconnecting; its handles went with it.
        .catchError(
          (Object _) {},
          test: (e) => e is Smb2Exception && (!reports || e.isNetworkFailure),
        );
  }

  /// Closes [handle] without waiting: for a call that failed or was
  /// cancelled, whose close may queue behind a read stuck on the network. A
  /// later delete, rename or write of the same path waits for the close.
  void _closeLater(Smb2PoolHandle handle) => unawaited(closeHandle(handle));

  /// Runs [batch] and returns the changes it did not make, as [Batch] answers;
  /// null when the connection failed and nothing says which it made. The
  /// slot has reconnected then, or a live worker is left to go on with.
  /// [late] as in [_settle].
  Future<Map<int, int>?> _batch(
    Batch batch,
    Smb2CancelToken? cancelToken, {
    void Function()? late,
    bool undoing = false,
  }) async {
    try {
      return await _settle<Map<int, int>>(
        batch,
        path: batch.paths.first,
        cancelToken: cancelToken,
        late: late,
        undoing: undoing,
      );
    } on Smb2Exception catch (e) {
      if (e.isCancelled || _closed) rethrow;
      if (e.isNetworkFailure && !_anyUsable) rethrow;
      return null;
    }
  }
}

/// Runs [send], a call that writes [data], with one copy of it made now:
/// the call sends the bytes it was given, though it waits before it is sent
/// (the check of an idle line, a reconnect) or is repeated after a network
/// failure, and the caller has changed [data] meanwhile. Each attempt takes
/// a hold of its own: the worker only reads the copy, so a repeat may share
/// it with one a dead worker has not let go of.
Future<void> _withCopy(
  Uint8List data,
  Future<void> Function(NativeChunk Function() buffer) send,
) async {
  final chunk = _native(data);
  try {
    await send(() => chunk..hold());
  } finally {
    chunk.release();
  }
}

/// A copy of [data] in a `malloc` buffer for a write request. The copy is
/// made in the calling isolate, at memory speed (about 9 ms for 64 MiB);
/// [Worker] frees the buffer once the request is done or never sent.
NativeChunk _native(Uint8List data) {
  final buf = malloc<Uint8>(max(data.length, 1));
  buf.asTypedList(data.length).setAll(0, data);
  return singleChunk(buf.address, data.length);
}
