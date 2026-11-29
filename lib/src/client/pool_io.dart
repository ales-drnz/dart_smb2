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
