// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The calls the pool's workers make on a client beyond its own API: reads
/// into a buffer the main isolate lends, and server-side copies.
part of '../smb2_client.dart';

/// Reads up to [length] bytes of [handle] at [offset] into the native
/// buffer at [address], which holds at least [length] bytes and stays the
/// caller's, and returns the bytes read: fewer only when the file ends.
@internal
int readNativeInto(
  Smb2Client client,
  Smb2Handle handle,
  int address, {
  int offset = 0,
  required int length,
}) {
  final fh = client._live(handle);
  _checkRange(offset, length, handle.path);
  final ctx = client._ctx;
  final buf = Pointer<Uint8>.fromAddress(address);
  // As readNative: at most one MaxReadSize per call.
  final max = smb2_get_max_read_size(ctx);
  final chunk = max > 0 ? max : _readChunkFallback;
  var done = 0;
  while (done < length) {
    final want = length - done < chunk ? length - done : chunk;
    final n = smb2_pread(ctx, fh, buf + done, want, offset + done);
    if (n < 0) throw _error(ctx, 'Read failed', rc: n, path: handle.path);
    if (n == 0) break; // End of file.
    if (n > want) throw _overrun('Read', n, want, handle.path);
    done += n;
  }
  return done;
}

/// Copies [length] bytes of [source] at [offset] to [target] at the same
/// offset, on the server (FSCTL_SRV_COPYCHUNK_WRITE: [target] needs only
/// write access), and returns the bytes copied.
///
/// The resume key that names [source] to the server is asked for on the
/// first copy from it and kept with the handle. The chunks stay within the
/// limits every server takes (Windows and Samba: 256 chunks of 1 MiB, 16
/// MiB a request); a server that answers with smaller limits is asked again
/// within them, and they are kept for the next copies of [client].
@internal
int copyChunks(
  Smb2Client client,
  Smb2Handle source,
  Smb2Handle target, {
  required int offset,
  required int length,
}) {
  final src = client._live(source);
  final dst = client._live(target);
  _checkRange(offset, length, source.path);
  if (length == 0) return 0;
  final ctx = client._ctx;
  final limits = _copyLimits[client] ??= _CopyLimits();
  return using((arena) {
    final key = arena<smb2_srv_copychunk_resume_key>();
    final known = _resumeKeys[source];
    if (known == null) {
      final rc = smb2_request_resume_key(ctx, src, key);
      if (rc < 0) {
        throw _error(ctx, 'Server-side copy failed', rc: rc, path: source.path);
      }
      _resumeKeys[source] = Uint8List.fromList([
        for (var i = 0; i < _resumeKeySize; i++) key.ref.resume_key[i],
      ]);
    } else {
      for (var i = 0; i < known.length; i++) {
        key.ref.resume_key[i] = known[i];
      }
    }
    final chunks = arena<smb2_srv_copychunk>(limits.chunks);
    final reply = arena<smb2_srv_copychunk_reply>();
    var done = 0;
    while (done < length) {
      var count = 0;
      var batch = 0;
      while (count < limits.chunks &&
          done + batch < length &&
          batch < limits.total) {
        var len = length - done - batch;
        if (len > limits.chunk) len = limits.chunk;
        if (len > limits.total - batch) len = limits.total - batch;
        (chunks + count).ref
          ..source_offset = offset + done + batch
          ..target_offset = offset + done + batch
          ..length = len
          ..reserved = 0;
        count++;
        batch += len;
      }
      reply.ref
        ..chunks_written = 0
        ..chunk_bytes_written = 0
        ..total_bytes_written = 0;
      final rc = smb2_copychunk(
        ctx,
        SMB2_FSCTL_SRV_COPYCHUNK_WRITE,
        key,
        dst,
        chunks,
        count,
        reply,
      );
      if (rc < 0) {
        // STATUS_INVALID_PARAMETER comes with the server's own limits:
        // ask again within them, if they are smaller.
        if (limits.shrink(
          reply.ref.chunks_written,
          reply.ref.chunk_bytes_written,
          reply.ref.total_bytes_written,
        )) {
          continue;
        }
        throw _error(ctx, 'Server-side copy failed', rc: rc, path: target.path);
      }
      final wrote = reply.ref.total_bytes_written;
      if (wrote > batch) {
        throw _overrun('Server-side copy', wrote, batch, target.path);
      }
      if (wrote == 0) {
        throw Smb2Exception(
          'Server-side copy made no progress at ${offset + done}',
          type: Smb2ErrorType.io,
          path: source.path,
        );
      }
      done += wrote;
    }
    return done;
  });
}

/// The resume key of each source handle, asked for once per open.
final Expando<Uint8List> _resumeKeys = Expando('resume key');

/// The copy limits each client keeps.
final Expando<_CopyLimits> _copyLimits = Expando('copy limits');

/// Bytes in a resume key (SMB2_SRV_COPYCHUNK_RESUME_KEY_SIZE).
const int _resumeKeySize = 24;

/// The limits of one copy request: chunks, bytes per chunk and in all.
final class _CopyLimits {
  int chunks = 16;
  int chunk = 1024 * 1024;
  int total = 16 * 1024 * 1024;

  /// Takes the server's limits, when they are smaller than these; whether
  /// they were.
  bool shrink(int maxChunks, int maxChunk, int maxTotal) {
    if (maxChunks <= 0 || maxChunk <= 0 || maxTotal <= 0) return false;
    final smaller = maxChunks < chunks || maxChunk < chunk || maxTotal < total;
    if (!smaller) return false;
    if (maxChunks < chunks) chunks = maxChunks;
    if (maxChunk < chunk) chunk = maxChunk;
    if (maxTotal < total) total = maxTotal;
    return true;
  }
}

/// The whole-file calls this isolate has made in one request, for the
/// tests.
@internal
int debugFileCompounds = 0;

/// What libsmb2 returns when one compound cannot carry the call (E2BIG, 7 on
/// every platform it builds for): the caller goes through a handle instead.
const int _e2big = 7;

/// STATUS_STOPPED_ON_SYMLINK: the CREATE of a compound does not follow a
/// link, which an open through a handle does.
const int _stoppedOnSymlink = 0x8000002D;

/// ENOLINK, what libsmb2 maps [_stoppedOnSymlink] to, as the platform
/// numbers it (libsmb2's compat.h gives Windows 121, as its CRT does).
final int _enolink = switch (libcFamily) {
  LibcFamily.darwin => 97,
  LibcFamily.windows => 121,
  LibcFamily.linux || null => 67,
};

/// Whether [rc], the result of a compound on [ctx], is its CREATE stopping
/// on a link: the errno says so, and the NT status, which libsmb2 keeps in
/// a signed int and does not clear between calls, tells it from another
/// ENOLINK.
bool _stoppedOn(Pointer<smb2_context> ctx, int rc) =>
    rc == -_enolink && smb2_get_nterror(ctx) & 0xFFFFFFFF == _stoppedOnSymlink;

/// Reads up to [length] bytes of [path] at [offset] with one request
/// (CREATE, READ and CLOSE in a compound), into a buffer of its own, and
/// returns its address, the bytes read (fewer only when the file ends; with
/// 0 the address is 0 and nothing is to free) and the size of the file.
/// Returns null, having sent nothing or only a CREATE that stopped on a
/// link, when the call has to go through a handle: more than one read
/// request carries, too few credits, or a link.
@internal
(int, int, int)? readFileOnce(
  Smb2Client client,
  String path, {
  int offset = 0,
  required int length,
}) {
  client._ensureConnected();
  _checkRange(offset, length, path);
  final ctx = client._ctx;
  final max = smb2_get_max_read_size(ctx);
  if (length == 0 || (max > 0 && length > max)) return null;
  final buf = allocateBytes(length, 'the read', path);
  try {
    final (n, size) = using((arena) {
      final out = arena<Uint64>();
      final n = smb2_read_file(
        ctx,
        _path(path, arena),
        offset,
        buf,
        length,
        out,
      );
      return (n, out.value);
    });
    if (n == -_e2big || _stoppedOn(ctx, n)) {
      malloc.free(buf);
      return null;
    }
    if (n < 0) throw _error(ctx, 'Read failed', rc: n, path: path);
    if (n > length) throw _overrun('Read', n, length, path);
    debugFileCompounds++;
    if (n == 0) {
      malloc.free(buf);
      return (0, 0, size);
    }
    // The list made of it counts only its bytes for the GC: a buffer far
    // larger than what it holds (a first read of almost 1 MiB for a small
    // file) moves
    // into one of its size.
    if (n <= length ~/ 2) {
      final fit = malloc<Uint8>(n);
      fit.asTypedList(n).setAll(0, buf.asTypedList(n));
      malloc.free(buf);
      return (fit.address, n, size);
    }
    return (buf.address, n, size);
  } catch (_) {
    malloc.free(buf);
    rethrow;
  }
}

/// Writes [length] bytes from the native buffer at [address] to [path] at
/// [offset] with one request (CREATE, WRITE and CLOSE in a compound),
/// creating the file and, with [truncate], emptying it first, as
/// [Smb2Client.openFileWrite] does. Returns whether it did: false, having
/// sent nothing or only a CREATE that stopped on a link, when the call has
/// to go through a handle. The buffer stays the caller's.
@internal
bool writeFileOnce(
  Smb2Client client,
  String path,
  int address,
  int length, {
  int offset = 0,
  bool truncate = false,
}) {
  client._ensureConnected();
  _checkRange(offset, length, path);
  final ctx = client._ctx;
  final max = smb2_get_max_write_size(ctx);
  if (length == 0 || (max > 0 && length > max)) return false;
  final n = using(
    (arena) => smb2_write_file(
      ctx,
      _path(path, arena),
      truncate ? SMB2_WRITE_FILE_TRUNCATE : 0,
      offset,
      Pointer<Uint8>.fromAddress(address),
      length,
      arena<Uint64>(),
    ),
  );
  if (n == -_e2big || _stoppedOn(ctx, n)) {
    return false;
  }
  if (n < 0) throw _error(ctx, 'Write failed', rc: n, path: path);
  if (n > length) throw _overrun('Write', n, length, path);
  debugFileCompounds++;
  // A short write is written again through a handle, which repeats the same
  // bytes at the same offsets and goes on with the rest.
  return n == length;
}

/// The first read of a whole file: all of a small one in one request, and
/// a larger one's first part, which the rest is read after. Under 1 MiB by
/// 64 KiB: libsmb2 refuses a compound read whose replies would not fit in
/// a MaxTransactSize of 1 MiB with room to spare, which ksmbd negotiates.
const int _firstRead = 1024 * 1024 - 64 * 1024;

/// Reads the whole file at [path] into a native buffer of its own, and
/// returns its address and length (0 and 0 for an empty file): in one
/// request when it fits in [_firstRead], else that request's bytes and the
/// rest through a handle, as far as the file goes then.
@internal
(int, int) readFileNative(Smb2Client client, String path) {
  final once = readFileOnce(client, path, length: _firstRead);
  if (once == null) {
    final (h, size) = client.openFileWithSize(path);
    try {
      return client.readNative(h, length: size);
    } finally {
      client.closeHandle(h);
    }
  }
  final (address, n, size) = once;
  if (n < _firstRead || size <= n) return (address, n);
  final first = Pointer<Uint8>.fromAddress(address);
  final Pointer<Uint8> all;
  try {
    all = allocateBytes(size, 'the read', path);
  } on Smb2Exception {
    malloc.free(first);
    rethrow;
  }
  all.asTypedList(n).setAll(0, first.asTypedList(n));
  malloc.free(first);
  try {
    final h = client.openFile(path);
    try {
      final rest = readNativeInto(
        client,
        h,
        (all + n).address,
        offset: n,
        length: size - n,
      );
      return (all.address, n + rest);
    } finally {
      client.closeHandle(h);
    }
  } catch (_) {
    malloc.free(all);
    rethrow;
  }
}

/// Runs [body] with [fd] able to interrupt the sync calls it makes: once
/// [token] comes on [fd], the call in progress fails with a
/// [Smb2ErrorType.cancelled] error and the connection stays up; its
/// requests complete without it.
@internal
T interruptible<T>(Smb2Client client, int fd, int token, T Function() body) {
  smb2_set_interrupt_fd(client._ctx, fd, token);
  try {
    return body();
  } finally {
    if (client._ctx != nullptr) smb2_set_interrupt_fd(client._ctx, -1, 0);
  }
}
