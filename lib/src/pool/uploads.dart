// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Uploads, streamed writes and copies through a pool.
part of 'pool.dart';

/// The writes [_Sequential] keeps sent on a handle when the pool has other
/// workers, or is pipelined: the next one waits on the worker while the
/// server takes the one before, so the worker does not wait for this isolate
/// between two.
const int _writeAhead = 2;

/// The uploads and copies of [Smb2Pool].
mixin _PoolUploads on _PoolCore, _PoolCalls, _PoolServerCopy, _PoolTransfers {
  /// Replaces the content of [path] with [chunks], written in order through
  /// one handle, and returns the bytes written.
  ///
  /// The next chunk is asked for while the server takes the one before.
  /// Chunks smaller than 1 MiB that come meanwhile go out together, so a
  /// source of small ones, as a [File] or a web download is, does not wait a
  /// round trip for each. No more than two writes, and 1 MiB that waits for
  /// them, are in memory at a time.
  ///
  /// Each write goes to its own offset, so after a network failure the pool
  /// reconnects, reopens the file (without emptying it again) and writes it
  /// once more.
  ///
  /// [onProgress] gets the bytes the server has taken so far and [length],
  /// the total the caller expects (-1 when not given), after each chunk, as
  /// [streamFile] reports a download.
  Future<int> streamWrite(
    String path,
    Stream<Uint8List> chunks, {
    int? length,
    void Function(int sent, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) => _writeThrough(
    path,
    (writer) async {
      final source = StreamIterator(chunks);
      try {
        // A source that stalls does not hold a cancelled call.
        while (await _orCancel(source.moveNext(), cancelToken, path)) {
          final chunk = source.current;
          if (chunk.isNotEmpty) await writer.addBytes(chunk);
        }
      } catch (_) {
        final end = source.cancel();
        // A source that stalls may not end either: a cancelled call does
        // not wait for it.
        if (cancelToken?.isCancelled ?? false) {
          end.ignore();
        } else {
          await end.catchError((Object _) {});
        }
        rethrow;
      }
    },
    length: length,
    onProgress: onProgress,
    cancelToken: cancelToken,
  );

  /// Opens [path] for writing, emptied, lets [fill] write it in order
  /// through a [_Sequential], and returns the bytes written. On a failure
  /// the handle is closed without waiting.
  Future<int> _writeThrough(
    String path,
    Future<void> Function(_Sequential writer) fill, {
    int? length,
    void Function(int sent, int total)? onProgress,
    Smb2CancelToken? cancelToken,
    bool temporary = false,
  }) async {
    final handle = await _openWrite(
      path,
      truncate: true,
      temporary: temporary,
      cancelToken: cancelToken,
    );
    final writer = _Sequential(
      this,
      handle,
      ahead: workerCount > 1 || _params.pipelined ? _writeAhead : 1,
      total: length ?? -1,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    try {
      await fill(writer);
      await writer.flush();
    } catch (_) {
      writer.drop();
      _closeLater(handle);
      rethrow;
    }
    await _closeWritten(handle);
    return writer.offset;
  }

  /// Uploads the local file [source] to [path] and returns the bytes
  /// written: the counterpart of [downloadToFile].
  ///
  /// The file is read in chunks of [chunkSize] and written to a temporary
  /// file next to [path] (`<path>.part-<random>`, a long name cut to fit),
  /// which replaces [path] only once complete (a rename with `overwrite`), so readers of [path]
  /// never see half a file. A failure or a cancellation through
  /// [cancelToken] removes the temporary file and throws; [path] is left as
  /// it was. [onProgress] gets the bytes the server has taken and the file
  /// size after each chunk.
  ///
  /// A file of one chunk, up to 1 MiB, that is new on the share goes in one
  /// request instead, straight to [path]: nobody can open it before it is
  /// whole, though a listing may show it empty for an instant. It is sent
  /// whole, so a cancellation meanwhile waits for it, 5 seconds at most, and
  /// the upload succeeds when it did. Only when the connection is lost, or
  /// answers nothing or too slowly for those 5 seconds, or [onProgress]
  /// throws, may the call fail and the whole file be there.
  ///
  /// Without [overwrite], a file or directory at [path] fails the call with
  /// [Smb2ErrorType.alreadyExists] and is left as it was. A file of one
  /// request, as above, is created only if nothing is there. For an empty
  /// one, or a larger one, the path is
  /// looked at before any data is sent, and by the server at the final
  /// rename: Samba may let two that end at the same moment both take the
  /// path, and the last one stays.
  ///
  /// [modified] becomes the last-modified time of the file, which it has as
  /// soon as it is complete at [path]. A file of 1 MiB at most gets it in the
  /// request that writes it, a larger one in one more. It must be after the
  /// Unix epoch, as for [setFileTimes]. A server that refuses it fails the
  /// upload.
  Future<int> uploadFile(
    String source,
    String path, {
    bool overwrite = true,
    DateTime? modified,
    int chunkSize = Smb2Pool.defaultChunkSize,
    void Function(int sent, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) async {
    _checkChunkSize(chunkSize, path);
    final modifiedUs = modified?.microsecondsSinceEpoch;
    if (modifiedUs != null && modifiedUs <= 0) {
      throw Smb2Exception(
        'uploadFile needs a time after the Unix epoch',
        type: Smb2ErrorType.invalidParam,
        path: path,
      );
    }
    final RandomAccessFile input;
    final int size;
    try {
      input = await File(source).open();
      size = await input.length();
    } on FileSystemException catch (e, st) {
      throw Smb2Exception(
        'Cannot read $source: ${e.message}',
        // A missing folder on the way is error 3 on Windows, not 2.
        type: e is PathNotFoundException
            ? Smb2ErrorType.notFound
            : Smb2ErrorType.io,
        path: source,
        cause: e,
        stackTrace: st,
      );
    }
    // Each chunk is read from disk into a buffer of the pool's and written
    // from there, with no copy into a buffer of its own.
    Future<void> fill(_Sequential writer) async {
      while (true) {
        final chunk = _chunks.acquire(chunkSize);
        try {
          final n = await input.readInto(chunk.view(chunkSize));
          if (n == 0) return;
          await writer.addChunk(chunk, n);
        } finally {
          chunk.release();
        }
      }
    }

    try {
      if (size > 0 && size <= min(chunkSize, _smallFile)) {
        if (await _uploadSmall(
          input,
          size,
          path,
          cancelToken,
          overwrite: overwrite,
          modifiedUs: modifiedUs,
        )) {
          onProgress?.call(size, size);
          return size;
        }
        await input.setPosition(0);
      }
      if (!overwrite && await exists(path, cancelToken: cancelToken)) {
        throw _taken(path);
      }
      return await _viaPart(
        path,
        (part) async {
          final written = await _writeThrough(
            part,
            fill,
            length: size,
            onProgress: onProgress,
            cancelToken: cancelToken,
            temporary: true,
          );
          // Closed by now: a close would change the time again.
          if (modified != null) {
            await setFileTimes(
              part,
              modified: modified,
              cancelToken: cancelToken,
            );
          }
          return written;
        },
        cancelToken,
        overwrite: overwrite,
      );
    } on FileSystemException catch (e, st) {
      throw Smb2Exception(
        'Cannot read $source: ${e.message}',
        type: Smb2ErrorType.io,
        path: source,
        cause: e,
        stackTrace: st,
      );
    } finally {
      await input.close().catchError((Object _) => input);
    }
  }

  /// Uploads [input], a file of [size] bytes, to [path] with one request, or
  /// with one to a temporary file and a rename when [path] exists and may be
  /// replaced. Returns false, with [path] left as it was, when it has to go
  /// through a handle: the file has changed size, one request cannot carry
  /// it, or it failed in a way that a handle may not.
  Future<bool> _uploadSmall(
    RandomAccessFile input,
    int size,
    String path,
    Smb2CancelToken? cancelToken, {
    required bool overwrite,
    required int? modifiedUs,
  }) async {
    // One byte more tells a file that has grown.
    final chunk = _chunks.acquire(size + 1);
    try {
      if (await input.readInto(chunk.view(size + 1)) != size) return false;
      final request = CreateFile(path, size, modifiedUs: modifiedUs);
      final bool? created;
      try {
        created = await _create(request, chunk, cancelToken, null);
      } on _Unknown catch (e) {
        // The file at [path] may be this one or another's: when nothing may
        // be replaced, only its absence allows another try.
        if (!overwrite && await exists(path, cancelToken: cancelToken)) {
          throw e.failure;
        }
        return false;
      }
      if (created != null) return created;
      if (!overwrite) throw _taken(path);
      return await _viaPart(path, (part) async {
        void late() => _removePart(part).ignore();
        final request = CreateFile(part, size, modifiedUs: modifiedUs);
        try {
          if (await _create(request, chunk, cancelToken, late) ?? false) {
            return true;
          }
        } on _Unknown {
          // The removal of the temporary file below settles it.
        }
        throw const _NotCreated();
      }, cancelToken);
    } on _NotCreated {
      return false;
    } finally {
      chunk.release();
    }
  }

  /// Runs [request] with the bytes of [chunk]: true when it created the
  /// file, null when something is at its path, false when it did not for
  /// another reason. After a network failure the file may be there, whole:
  /// throws [_Unknown]. [late] as in [_settle].
  Future<bool?> _create(
    CreateFile request,
    NativeChunk chunk,
    Smb2CancelToken? cancelToken,
    void Function()? late,
  ) async {
    try {
      return await _settle<bool>(
        request,
        buffer: () => chunk..hold(),
        path: request.path,
        cancelToken: cancelToken,
        late: late,
      );
    } on Smb2Exception catch (e) {
      if (e.isCancelled || _closed) rethrow;
      // Not reconnected, and no other worker is live: another try would
      // only wait as long once more.
      if (e.isNetworkFailure && !_anyUsable) rethrow;
      if (e.isNetworkFailure) throw _Unknown(e);
      return e.type == Smb2ErrorType.alreadyExists ? null : false;
    }
  }

  /// Runs [write] on a new temporary path next to [path], then renames it
  /// over [path]; on any failure removes the temporary file, once there is
  /// a connection to do it on, and rethrows.
  Future<T> _viaPart<T>(
    String path,
    Future<T> Function(String part) write,
    Smb2CancelToken? cancelToken, {
    bool overwrite = true,
  }) => _undoable(() async {
    final part = _partOf(path);
    try {
      final result = await write(part);
      cancelToken?.throwIfCancelled(path: path);
      try {
        await _rename(
          Rename(part, path, overwrite: overwrite, endsTransfer: true),
          null,
        );
      } on Smb2Exception catch (e) {
        // Of the caller's path, not of the temporary one.
        if (overwrite || e.type != Smb2ErrorType.alreadyExists) rethrow;
        throw _taken(path);
      }
      return result;
    } catch (e) {
      if (!_closed) await _cleanedUp(_removePart(part), e);
      rethrow;
    }
  });

  /// Copies the file [source] to [destination] on the share and returns
  /// the bytes copied.
  ///
  /// [source] is copied to a temporary file next to [destination], which
  /// takes its place once complete. The server copies the data itself
  /// (FSCTL_SRV_COPYCHUNK_WRITE, 16 MiB a request), so it does not cross
  /// the network; a server that refuses that (not supported, or not
  /// allowed on the share) gets the data through this machine instead, in
  /// chunks of [chunkSize] as [downloadToFile] reads them, and so does
  /// every later copy of the pool. Without [overwrite], an existing
  /// [destination] fails with [Smb2ErrorType.alreadyExists], before any
  /// data is copied and again at the final rename. [onProgress] gets the
  /// bytes copied so far and the size of [source], after each request. A
  /// failure or a cancellation removes the temporary file and leaves
  /// [destination] as it was.
  Future<int> copy(
    String source,
    String destination, {
    bool overwrite = false,
    int chunkSize = Smb2Pool.defaultChunkSize,
    void Function(int copied, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) async {
    _checkChunkSize(chunkSize, source);
    // Both checks at once, on two workers when there are: a failure of the
    // second is observed here and still received by its `await`, after the
    // first, so the errors keep their order.
    final taken = overwrite
        ? null
        : (exists(destination, cancelToken: cancelToken)..ignore());
    final from = await stat(source, cancelToken: cancelToken);
    if (from.isDirectory) {
      throw Smb2Exception(
        'Is a directory: copy it with copyTree',
        type: Smb2ErrorType.isADirectory,
        path: source,
      );
    }
    if (taken != null && await taken) throw _taken(destination);
    final size = from.size;
    if (size > 0 && size <= _smallFile && !_serverCopyRefused) {
      // Copied and renamed in fewer round trips; what the batch does not
      // copy goes on below, which also says why it cannot be.
      final not = await _copyBatch(
        [source],
        [destination],
        [size],
        overwrite: overwrite,
        cancelToken: cancelToken,
      );
      if (not.isEmpty) {
        onProgress?.call(size, size);
        return size;
      }
    }
    return _copyFile(
      source,
      destination,
      size: size,
      overwrite: overwrite,
      chunkSize: chunkSize,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  /// Copies the files [sources], of [sizes] bytes, to [targets] with one
  /// [Batch], and returns the indexes of those it did not copy. Without
  /// [overwrite] nothing was at [targets] just before.
  Future<List<int>> _copyBatch(
    List<String> sources,
    List<String> targets,
    List<int> sizes, {
    required bool overwrite,
    Smb2CancelToken? cancelToken,
  }) => _undoable(() async {
    final parts = [for (final to in targets) _partOf(to)];
    final List<int>? not;
    try {
      not = await _batch(
        Batch.copy(sources, parts, targets, overwrite: overwrite),
        cancelToken,
        late: () => _removeParts(parts).ignore(),
      );
    } catch (e) {
      // Cancelled, or no connection left: as below.
      if (!_closed) await _cleanedUp(_removeParts(parts), e);
      rethrow;
    }
    if (not != null) {
      Smb2Pool.debugServerCopies += sources.length - not.length;
      return not;
    }
    // The connection failed: a temporary file may be left of each, and some
    // were copied. Copied again they would find themselves in the way.
    await _removeParts(parts);
    final left = <int>[];
    for (final (i, target) in targets.indexed) {
      cancelToken?.throwIfCancelled(path: target);
      if (overwrite || !await _isCopied(target, sizes[i], cancelToken)) {
        left.add(i);
      }
    }
    return left;
  });

  /// Whether a file of [size] bytes is at [path]: the rename that put it
  /// there came after all of its content.
  Future<bool> _isCopied(
    String path,
    int size,
    Smb2CancelToken? cancelToken,
  ) async {
    try {
      final st = await stat(path, cancelToken: cancelToken);
      return st.isFile && st.size == size;
    } on Smb2Exception catch (e) {
      if (e.isNotFound) return false;
      rethrow;
    }
  }

  /// Removes the temporary files [parts], those that are there. With no
  /// connection to do it on, the next reconnect does.
  Future<void> _removeParts(List<String> parts) async {
    try {
      final not = await _batch(
        Batch(BatchKind.delete, parts),
        null,
        undoing: true,
      );
      if (not != null) return;
    } on Smb2Exception {
      // As below.
    }
    if (!_ending) _leftovers.addAll(parts);
  }

  /// [copy] of the file [source], of [size] bytes, once [destination] is
  /// known to be free or [overwrite] set: the final rename still refuses a
  /// [destination] that appeared meanwhile, unless [overwrite].
  Future<int> _copyFile(
    String source,
    String destination, {
    required int size,
    required bool overwrite,
    required int chunkSize,
    void Function(int copied, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) => _viaPart(
    destination,
    (part) async =>
        await _serverCopy(
          source,
          part,
          onProgress: onProgress,
          cancelToken: cancelToken,
        ) ??
        await _writeThrough(
          part,
          // Each chunk read goes to the write in the buffer it came in.
          (writer) => _readChunks(
            source,
            chunkSize: chunkSize,
            cancelToken: cancelToken,
            consume: (filled, _, _) =>
                writer.addChunk(filled.chunk, filled.length),
          ),
          length: size,
          onProgress: onProgress,
          cancelToken: cancelToken,
          temporary: true,
        ),
    cancelToken,
    overwrite: overwrite,
  );
}

/// The largest file that an upload sends in one request and that a copy
/// makes in a [Batch].
const int _smallFile = 1024 * 1024;

/// Something is at [path], which is not to be replaced.
Smb2Exception _taken(String path) => Smb2Exception(
  'The destination exists',
  type: Smb2ErrorType.alreadyExists,
  path: path,
);

/// The connection was lost with the reply to a [CreateFile]: the file may be
/// there, whole.
final class _Unknown implements Exception {
  const _Unknown(this.failure);

  /// The network failure.
  final Smb2Exception failure;
}

/// The temporary file of a small upload was not created in one request.
final class _NotCreated implements Exception {
  const _NotCreated();
}

/// Writes through one handle at consecutive offsets, in order, keeping up
/// to [_ahead] writes sent: with two, the next is queued on the worker
/// while the server takes the one before. [onProgress] gets the bytes the
/// server has taken, piece by piece in file order.
///
/// Small pieces do not wait a round trip each: those that come while a write
/// is on its way go out together once it is back, or once they make
/// [_joined] bytes.
///
/// Each write is repeated after a network failure as
/// [_PoolCore._onHandle] repeats it, at its own offset, so the writes
/// sent ahead are repeated too and the file ends the same.
final class _Sequential {
  _Sequential(
    this._pool,
    this._handle, {
    required int ahead,
    required this.total,
    this.onProgress,
    this.cancelToken,
  }) : _ahead = ahead;

  final _PoolCore _pool;
  final Smb2PoolHandle _handle;
  final int _ahead;

  /// The total passed to [onProgress].
  final int total;
  final void Function(int sent, int total)? onProgress;
  final Smb2CancelToken? cancelToken;

  /// The writes sent and not yet taken, with the offsets their pieces end
  /// at.
  final Queue<(Future<void>, List<int>)> _sent = Queue();

  /// How many of [_sent] the server has not answered.
  int _inFlight = 0;

  /// The pieces that wait for the write in flight, one after the other in a
  /// buffer of the pool's, their bytes and the offsets they end at.
  NativeChunk? _waiting;
  int _waitingLength = 0;
  List<int> _waitingEnds = [];

  /// Whether a write failed, which the next piece finds out.
  bool _failed = false;

  /// Whether the writer was given up: nothing more is sent.
  bool _dropped = false;

  /// Where the next write goes: the bytes sent so far.
  int offset = 0;

  /// Writes a copy of [data], made now, so the caller may reuse it;
  /// completes once there is room for more.
  Future<void> addBytes(Uint8List data) {
    cancelToken?.throwIfCancelled(path: _handle.path);
    if (_waitingLength + data.length > _joined) _sendWaiting();
    if (data.length >= _joined || (_inFlight == 0 && _waiting == null)) {
      final chunk = _native(data);
      try {
        _send(chunk, data.length, [offset + data.length]);
      } finally {
        chunk.release();
      }
      // A small one leaves room for those that wait behind it.
      return _settle(data.length >= _joined ? _ahead - 1 : 1);
    }
    final waiting = _waiting ??= _pool._chunks.acquire(_joined);
    waiting.view(_joined).setAll(_waitingLength, data);
    _waitingLength += data.length;
    _waitingEnds.add(offset + _waitingLength);
    return _settle(_failed ? 0 : 1);
  }

  /// Writes the first [length] bytes of [chunk], which it holds until the
  /// write is done; completes once no more than [_ahead] - 1 writes are
  /// left in flight.
  Future<void> addChunk(NativeChunk chunk, int length) {
    _send(chunk, length, [offset + length]);
    return _settle(_ahead - 1);
  }

  /// Sends the pieces that wait, if any.
  void _sendWaiting() {
    final chunk = _waiting;
    if (chunk == null) return;
    final length = _waitingLength, ends = _waitingEnds;
    _waiting = null;
    _waitingLength = 0;
    _waitingEnds = [];
    try {
      _send(chunk, length, ends);
    } finally {
      chunk.release();
    }
  }

  void _send(NativeChunk chunk, int length, List<int> ends) {
    cancelToken?.throwIfCancelled(path: _handle.path);
    final at = offset;
    chunk.hold();
    final write = _pool
        ._onHandle<void>(
          _handle,
          (id) => WriteHandle(id, length, at, ordered: false),
          // A hold for each attempt: the worker only reads it, so a repeat
          // may share it with one a dead worker has not let go of.
          buffer: () => chunk..hold(),
          cancelToken: cancelToken,
        )
        .whenComplete(chunk.release);
    _inFlight++;
    offset += length;
    // Observed here; the `await` in [_settle] still receives its failure.
    unawaited(
      write.then((_) => _answered(true), onError: (_) => _answered(false)),
    );
    _sent.add((write, ends));
  }

  /// A write is over: once the server has [taken] it, what came meanwhile
  /// goes next.
  void _answered(bool taken) {
    _inFlight--;
    _failed |= !taken;
    final stopped = _failed || _dropped || (cancelToken?.isCancelled ?? false);
    if (_inFlight == 0 && !stopped) _sendWaiting();
  }

  /// Waits until every write is taken.
  Future<void> flush() {
    _sendWaiting();
    return _settle(0);
  }

  /// Forgets the writes still in flight and those that wait, after a
  /// failure.
  void drop() {
    _dropped = true;
    _sent.clear();
    _waiting?.release();
    _waiting = null;
  }

  Future<void> _settle(int left) async {
    while (_sent.length > left) {
      final (write, ends) = _sent.first;
      await write;
      _sent.removeFirst();
      for (final end in ends) {
        onProgress?.call(end, total);
      }
    }
  }
}

/// The most bytes of small pieces that go out in one write.
const int _joined = 1024 * 1024;
