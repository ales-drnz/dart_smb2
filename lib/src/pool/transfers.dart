// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Streams and downloads through a pool.
part of 'pool.dart';

/// The reads [Smb2Pool.streamFile] keeps queued on its worker when the
/// pool has others, or is pipelined: a call queued behind them on the same
/// sync worker would wait for both, so a sync pool of one keeps one.
const int _readAhead = 2;

/// The most the first chunk of a [Smb2Pool.streamFile] holds: little, so
/// that it is soon there on a slow link. The rest of [firstRead] follows,
/// then whole chunks.
const int _firstChunk = 128 * 1024;

/// How long the chunk [at] bytes after the start of a [Smb2Pool.streamFile]
/// is, unless the stream ends before.
int _streamChunk(int at, int chunkSize) =>
    at < firstRead ? min(chunkSize, firstRead - at) : chunkSize;

/// Where a stream waits while its listener is paused.
final class _Pause {
  Completer<void>? _over;

  /// Completes at the next [end].
  Future<void> get over => (_over ??= Completer<void>()).future;

  void end() {
    _over?.complete();
    _over = null;
  }
}

/// The streams and downloads of [Smb2Pool].
mixin _PoolTransfers on _PoolCore, _PoolCalls, _PoolServerCopy {
  /// Streams the file at [path] in chunks of [chunkSize] bytes, keeping
  /// one handle open for the whole read and the next chunk in flight while
  /// the listener handles the current one.
  ///
  /// The stream covers the bytes from [start] to [end] (exclusive), or to
  /// the end of the file without [end] or when the file ends first. The
  /// open brings the first chunk in the same request: 128 KiB at most, so
  /// that the first bytes come soon whatever [chunkSize] is. One more
  /// within the first 960 KiB can be shorter than the others, which have
  /// [chunkSize] bytes.
  /// A negative [start], or an [end] before it, throws
  /// [Smb2ErrorType.invalidParam].
  ///
  /// The stream waits while its listener is paused, so at most three chunks
  /// are in memory: the one the listener has and two read ahead, or one
  /// when the pool has a single worker that is not pipelined, which every
  /// other call shares.
  /// [onProgress] gets the bytes received so far and the bytes the stream
  /// covers (the file size, from 0 to the end) after each chunk.
  /// The stream ends with its last chunk, and the file is closed just after:
  /// another client may find it in use for a moment longer, while a change
  /// of it by this pool waits.
  /// Cancelling the subscription closes the
  /// handle, and its future completes without error; [cancelToken] also
  /// closes it, and ends the stream with a [Smb2ErrorType.cancelled]
  /// error.
  Stream<Uint8List> streamFile(
    String path, {
    int chunkSize = Smb2Pool.defaultChunkSize,
    int start = 0,
    int? end,
    void Function(int received, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) {
    final controller = StreamController<Uint8List>();
    // The token of the stream's own requests, cancelled by [cancelToken]
    // and by the listener leaving.
    final reads = Smb2CancelToken();
    var unlink = _noop;
    var unwatch = _noop;
    var stopped = false;
    final pause = _Pause();
    Future<void>? pumping;

    Future<void> pump() async {
      Smb2PoolHandle? handle;
      // The reads sent and not yet handed to the listener, in file order.
      final ahead = Queue<Future<FilledChunk>>();
      // The one taken from there and not handed over yet.
      Future<FilledChunk>? held;
      try {
        _checkStream(path, chunkSize, start, end);
        unlink = _follow(cancelToken, reads);
        final (opened, first, stop, total) = await _openStream(
          path,
          chunkSize,
          start,
          end,
          reads,
        );
        handle = opened;
        // At the cancel itself: a change of the file that follows it waits
        // for the close.
        reads.register(() => _closeLater(opened));
        var received = 0;
        var head = first.isEmpty ? null : first;
        var sent = start + first.length;
        final depth = _streamDepth;
        void refill() {
          while (ahead.length < depth && sent < stop && !stopped) {
            final n = min(_streamChunk(sent - start, chunkSize), stop - sent);
            ahead.add(_fetchChunk(opened, path, sent, n, reads));
            sent += n;
          }
        }

        refill();
        while (head != null || ahead.isNotEmpty) {
          final FilledChunk? filled;
          if (head == null) {
            held = ahead.first;
            filled = await held;
            unawaited(ahead.removeFirst());
          } else {
            filled = null;
          }
          if (stopped) return;
          final size = head?.length ?? filled!.length;
          if (size == 0) throw _shrank(received, total, path);
          // A chunk waits here while the listener holds the one before, and
          // no read is sent meanwhile: depth + 1 in memory at most.
          bool waits() => controller.isPaused && !reads.isCancelled && !_closed;
          while (waits() && !stopped) {
            await pause.over;
          }
          if (stopped) return;
          // Nobody may ever resume it: a closed pool keeps no chunk for it.
          if (controller.isPaused) _ensureStillOpen(path);
          reads.throwIfCancelled(path: path);
          received += size;
          // A short chunk means the file ended early: a read queued after
          // it comes back empty and fails the stream above, and after the
          // last one the check below does.
          refill();
          onProgress?.call(received, total);
          final chunk = head ?? filled!.chunk.handOver(size);
          head = null;
          held = null;
          controller.add(chunk);
        }
        if (received < total) throw _shrank(received, total, path);
        // The stream does not wait for the close: a delete or a rename of the
        // file by this pool does. Another client may find it open for a round
        // trip more, as after [Smb2Pool.withFile].
        handle = null;
        _closeLater(opened);
      } catch (e, st) {
        if (!stopped) controller.addError(e, st);
      } finally {
        unlink();
        unwatch();
        // Reads still in flight when the listener left: drop their results.
        // [held] may still be the first of [ahead]: a set has it once.
        <Future<FilledChunk>>{?held, ...ahead}.forEach(_dropChunk);
        // Left early: the close may queue behind a read stuck on the network.
        if (handle != null) _closeLater(handle);
        if (!stopped) unawaited(controller.close());
      }
    }

    // A cancel wakes a paused stream too: one registration for the whole
    // stream, not a listener per pause.
    reads.register(pause.end);
    controller.onListen = () {
      unwatch = _closing.register(pause.end);
      pumping = pump();
    };
    controller.onResume = pause.end;
    controller.onCancel = () {
      stopped = true;
      // Ends the requests in flight at once: their results are not wanted.
      reads.cancel();
      pause.end();
      return pumping;
    };
    return controller.stream;
  }

  /// Reads the [length] bytes at [offset] of [handle] for a stream, in a
  /// native buffer: the chunk becomes a list the GC knows only as the
  /// listener gets it (see [NativeChunk.handOver]).
  ///
  /// The read may fail while the chunk before it waits for the listener;
  /// the future is marked observed so the failure is not reported as
  /// unhandled. An `await` on it still receives it.
  Future<FilledChunk> _fetchChunk(
    Smb2PoolHandle handle,
    String path,
    int offset,
    int length,
    Smb2CancelToken reads,
  ) => _onHandle(
    handle,
    (id) => ReadHandleInto(id, offset, length),
    buffer: () =>
        singleChunk(allocateBytes(length, 'the read', path).address, length),
    cancelToken: reads,
  )..ignore();

  /// Frees the chunk of a [read] nobody will take, once it is there.
  void _dropChunk(Future<FilledChunk> read) => unawaited(
    read.then<void>((f) => f.chunk.release(), onError: (Object _) {}),
  );

  /// How many reads a stream keeps queued on its worker: [_readAhead], so
  /// the worker starts the next one as soon as it hands one back instead
  /// of waiting for the stream's isolate to ask (a busy frame there no
  /// longer stalls the transfer); one when the pool has a single worker
  /// that is not pipelined, which every other call shares.
  int get _streamDepth => workerCount > 1 || _params.pipelined ? _readAhead : 1;

  /// Opens [path] for a [Smb2Pool.streamFile] from [start] to [end], with
  /// its first chunk of [chunkSize] or [_firstChunk] at most in the same
  /// request, and returns the handle, that chunk, where the stream stops and
  /// the bytes it covers.
  Future<(Smb2PoolHandle, Uint8List, int, int)> _openStream(
    String path,
    int chunkSize,
    int start,
    int? end,
    Smb2CancelToken reads,
  ) async {
    // What one request brings with the open, so the first bytes do not wait
    // for a whole chunk.
    final piece = min(chunkSize, _firstChunk);
    final asked = end == null ? piece : min(piece, end - start);
    final (opened, first, size) = await _openRead(
      path,
      start,
      asked,
      cancelToken: reads,
    );
    final stop = end == null ? size : min(end, size);
    final total = max(0, stop - start);
    // Fewer bytes than the file holds there only when it shrank meanwhile.
    if (first.length < min(asked, total)) {
      _closeLater(opened);
      throw _shrank(first.length, total, path);
    }
    return (opened, first, stop, total);
  }

  /// Throws [Smb2ErrorType.invalidParam] for a [Smb2Pool.streamFile] of
  /// [path] with a [chunkSize] that is not positive, or a range from
  /// [start] to [end] that is not one of a file.
  static void _checkStream(String path, int chunkSize, int start, int? end) {
    _checkChunkSize(chunkSize, path);
    if (start < 0 || (end != null && end < start)) {
      throw Smb2Exception(
        'The range $start..$end is not one of a file',
        type: Smb2ErrorType.invalidParam,
        path: path,
      );
    }
  }

  /// Downloads [path] to the local file [destination] and returns the
  /// bytes written.
  ///
  /// The data goes to a temporary file next to [destination] as it
  /// arrives, at the pace the disk takes it, and is renamed to
  /// [destination] only once complete. A failure or a cancellation through
  /// [cancelToken] removes the temporary file and throws a
  /// [Smb2Exception] (of type [Smb2ErrorType.cancelled] for a
  /// cancellation); whatever was at [destination] before is left as it
  /// was. Two downloads to the same [destination] never share a temporary
  /// file.
  Future<int> downloadToFile(
    String path,
    String destination, {
    int chunkSize = Smb2Pool.defaultChunkSize,
    void Function(int received, int total)? onProgress,
    Smb2CancelToken? cancelToken,
  }) async {
    final File part;
    final RandomAccessFile out;
    try {
      part = await _createPart(destination);
      out = await part.open(mode: FileMode.writeOnly);
    } on FileSystemException catch (e, st) {
      throw Smb2Exception(
        'Cannot write $destination: ${e.message}',
        type: Smb2ErrorType.io,
        path: destination,
        cause: e,
        stackTrace: st,
      );
    }
    var written = 0;
    try {
      // Each chunk in a buffer of the pool's, written to disk from there.
      await _readChunks(
        path,
        chunkSize: chunkSize,
        cancelToken: cancelToken,
        consume: (filled, received, size) async {
          onProgress?.call(received, size);
          await out.writeFrom(filled.bytes);
          written += filled.length;
        },
      );
      await out.close();
      cancelToken?.throwIfCancelled(path: path);
      await part.rename(destination);
      return written;
    } catch (e, st) {
      await out.close().catchError((Object _) => out);
      await part.delete().catchError((Object _) => part);
      if (e is Smb2Exception) rethrow;
      if (e is FileSystemException) {
        throw Smb2Exception(
          'Cannot write $destination: ${e.message}',
          type: Smb2ErrorType.io,
          path: destination,
          cause: e,
          stackTrace: st,
        );
      }
      rethrow;
    }
  }

  /// Reads [path] in chunks, as [streamFile], into buffers that are used
  /// again: [onChunk] may read its bytes until its future completes, and
  /// not after: the next chunks overwrite them. Returns the bytes read.
  ///
  /// The `add` of an [IOSink] or of an `HttpClientRequest` keeps the bytes
  /// and sends them later: return the future of its `flush`.
  Future<int> readChunks(
    String path,
    FutureOr<void> Function(Uint8List bytes) onChunk, {
    int chunkSize = Smb2Pool.defaultChunkSize,
    Smb2CancelToken? cancelToken,
  }) => _readChunks(
    path,
    chunkSize: chunkSize,
    cancelToken: cancelToken,
    consume: (chunk, _, _) async => onChunk(chunk.chunk.lend(chunk.length)),
  );

  /// Reads [path] as [streamFile] does, with the same reads ahead, into
  /// buffers of the pool's, and hands each chunk in file order to
  /// [consume] with the bytes received so far and the file size. The chunk
  /// is released once [consume] completes: to keep it longer, hold it.
  /// Returns the bytes read.
  ///
  /// For the pool's own transfers: a chunk never reaches the caller of a
  /// public call, so the buffer goes back to the pool for the next read.
  Future<int> _readChunks(
    String path, {
    required int chunkSize,
    required Future<void> Function(FilledChunk chunk, int received, int size)
    consume,
    Smb2CancelToken? cancelToken,
  }) async {
    _checkChunkSize(chunkSize, path);
    // Ends the reads still in flight when the transfer stops early.
    final reads = Smb2CancelToken();
    final unlink = _follow(cancelToken, reads);
    Smb2PoolHandle? handle;
    final ahead = Queue<Future<FilledChunk>>();
    try {
      // The open brings the most that one request carries with it: all of a
      // small file.
      final asked = min(chunkSize, firstRead);
      final (opened, first, size) = await _openRead(
        path,
        0,
        asked,
        cancelToken: reads,
      );
      handle = opened;
      // As [streamFile].
      reads.register(() => _closeLater(opened));
      if (first.length < min(asked, size)) {
        throw _shrank(first.length, size, path);
      }
      // Each attempt gets a buffer of its own: a worker that died may still
      // be filling the one before.
      Future<FilledChunk> fetch(int offset) => _onHandle(
        opened,
        (id) => ReadHandleInto(id, offset, _chunkAt(offset, chunkSize, size)),
        buffer: () => _chunks.acquire(chunkSize),
        cancelToken: reads,
      )..ignore();
      final depth = _streamDepth;
      var sent = first.length;
      var received = first.length;
      void refill() {
        while (ahead.length < depth && sent < size) {
          ahead.add(fetch(sent));
          sent += _chunkAt(sent, chunkSize, size);
        }
      }

      refill();
      if (first.isNotEmpty) {
        reads.throwIfCancelled(path: path);
        final chunk = _chunks.acquire(first.length);
        try {
          chunk.view(first.length).setAll(0, first);
          await consume(FilledChunk(chunk, first.length), received, size);
        } finally {
          chunk.release();
        }
      }
      while (ahead.isNotEmpty) {
        final filled = await ahead.removeFirst();
        try {
          if (filled.length == 0) {
            throw _shrank(received, size, path);
          }
          reads.throwIfCancelled(path: path);
          received += filled.length;
          refill();
          await consume(filled, received, size);
        } finally {
          filled.chunk.release();
        }
      }
      if (received < size) {
        throw _shrank(received, size, path);
      }
      // A change of the file that follows waits for its close.
      handle = null;
      _closeLater(opened);
      return received;
    } finally {
      unlink();
      if (ahead.isNotEmpty) {
        reads.cancel();
        // A read that still completes hands its buffer back here; one cut
        // short gives it back when the worker answers.
        ahead.forEach(_dropChunk);
      }
      if (handle != null) _closeLater(handle);
    }
  }

  /// The bytes of the read of [_readChunks] at [offset] of a file of [size]:
  /// up to the next multiple of [chunkSize], as the first part is shorter.
  static int _chunkAt(int offset, int chunkSize, int size) =>
      min(chunkSize - offset % chunkSize, size - offset);
}

/// Cancels [reads] when [cancelToken] is cancelled, at once if it is
/// already; returns what unlinks them.
void Function() _follow(Smb2CancelToken? cancelToken, Smb2CancelToken reads) {
  if (cancelToken == null) return _noop;
  if (cancelToken.isCancelled) reads.cancel(cancelToken.reason);
  return cancelToken.register(() => reads.cancel(cancelToken.reason));
}

void _checkChunkSize(int chunkSize, String path) {
  if (chunkSize <= 0) {
    throw Smb2Exception(
      'chunkSize must be positive',
      type: Smb2ErrorType.invalidParam,
      path: path,
    );
  }
}

/// A read of [path] that ended at [received] of the [size] bytes its open
/// gave: the file was cut meanwhile.
Smb2Exception _shrank(int received, int size, String path) => Smb2Exception(
  'The file shrank while it was read: $received of $size bytes',
  type: Smb2ErrorType.io,
  path: path,
);

/// A new name for a temporary file next to [path]: its name, cut when the
/// whole would be longer than the 255 bytes most file systems take, and a
/// random end. A backslash separates names too with [windows], as on a
/// share.
String _partOf(String path, {bool windows = true}) {
  final end = '.part-${_partSuffix()}';
  final start = path.lastIndexOf(windows ? RegExp(r'[/\\]') : '/') + 1;
  final kept = StringBuffer(path.substring(0, start));
  var room = 255 - end.length;
  for (final rune in path.substring(start).runes) {
    room -= switch (rune) {
      < 0x80 => 1,
      < 0x800 => 2,
      < 0x10000 => 3,
      _ => 4,
    };
    if (room < 0) break;
    kept.writeCharCode(rune);
  }
  return '$kept$end';
}

/// The random end of a temporary file's name: 16 hex digits, so two
/// transfers to the same path do not meet (the remote one is opened without
/// a check that it is new).
String _partSuffix() {
  final random = Random();
  String half() => random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
  return '${half()}${half()}';
}

/// A new, empty file next to [destination] for a download to fill.
Future<File> _createPart(String destination) async {
  for (var attempt = 0; ; attempt++) {
    final part = File(_partOf(destination, windows: Platform.isWindows));
    try {
      return await part.create(exclusive: true);
    } on FileSystemException {
      if (attempt >= 8) rethrow;
    }
  }
}
