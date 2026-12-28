// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The calls the pool's workers make on a client beyond its own API: the
/// session of a lost connection, reads into a buffer the pool's isolate
/// lends, server-side copies, small files in one request, and the echoes
/// and closes with a time limit of their own.
part of '../smb2_client.dart';

/// Has the connects of [client] close [session] on the server, the session
/// of a connection that was lost ([sessionOf], 0 for none), with the files
/// it has open. The server holds them otherwise for as long as its own TCP
/// does not see that the line is gone.
@internal
void replaceSession(Smb2Client client, int session) =>
    client._lostSession = session;

/// The id of [client]'s session on the server; 0 when it is not known.
@internal
int sessionOf(Smb2Client client) => using((arena) {
  client._ensureConnected();
  final id = arena<Uint64>();
  return smb2_get_session_id(client._ctx, id) < 0 ? 0 : id.value;
});

/// Which file [handle] is on, as the reply to its open said.
@internal
FileIdentity identityOf(Smb2Handle handle) => using((arena) {
  final id = arena<smb2_file_identity>();
  smb2_fh_identity(handle._fh, id);
  return _identity(id.ref);
});

FileIdentity _identity(smb2_file_identity id) => FileIdentity(
  diskId: id.disk_id,
  created: id.creation_time,
  written: id.last_write_time,
  size: id.end_of_file,
);

/// A read that takes more than one open found another file at its path the
/// second time: what it has is of no use, and it starts again through one
/// handle.
final class _Replaced implements Exception {
  const _Replaced();
}

/// Throws [_Replaced] when [again], what a second open of a path found, is
/// not the file of the first, [file].
void _sameFile(FileIdentity file, FileIdentity again) {
  if (!file.isStill(again, writing: false)) throw const _Replaced();
}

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
/// 0 the address is 0 and nothing is to free) and which file it was.
/// Returns null, having sent nothing or only a CREATE that stopped on a
/// link, when the call has to go through a handle: more than one read
/// request carries, too few credits, a link, or a file replaced meanwhile.
@internal
(int, int, FileIdentity)? readFileOnce(
  Smb2Client client,
  String path, {
  int offset = 0,
  required int length,
}) {
  client._ensureConnected();
  _checkRange(offset, length, path);
  _lastStoppedOnLink = false;
  final ctx = client._ctx;
  final max = smb2_get_max_read_size(ctx);
  if (length == 0 || (max > 0 && length > max)) return null;
  final buf = allocateBytes(length, 'the read', path);
  try {
    final read = _readFileInto(client, path, buf, offset, length);
    if (read == null) {
      malloc.free(buf);
      return null;
    }
    var (n, file) = read;
    // A server may answer a read with fewer bytes than the file has there
    // (a legal short read): the rest comes through a handle.
    final end = _clamp(length, file.size - offset);
    if (n > 0 && n < end) {
      n += _readOnHandle(client, path, file, buf + n, offset + n, end - n);
    }
    // A first read of almost 1 MiB for a small file moves into a buffer of
    // its size.
    final (address, got) = _fitted(buf, n, length);
    return (address, got, file);
  } on _Replaced {
    malloc.free(buf);
    return null;
  } catch (_) {
    malloc.free(buf);
    rethrow;
  }
}

/// Reads up to [length] bytes of [path] at [offset] into [to] through a
/// handle of its own, as far as the file goes, and returns the bytes read:
/// what a short read in one request left. Throws [_Replaced] when [path] no
/// longer leads to [file], which that request read.
int _readOnHandle(
  Smb2Client client,
  String path,
  FileIdentity file,
  Pointer<Uint8> to,
  int offset,
  int length,
) {
  final h = client.openFile(path);
  try {
    _sameFile(file, identityOf(h));
    return readNativeInto(
      client,
      h,
      to.address,
      offset: offset,
      length: length,
    );
  } finally {
    client.closeHandle(h);
  }
}

/// The most of [length] bytes one request reads with its open:
/// [firstRead], or less on a server whose MaxReadSize is smaller (64 KiB
/// on one of SMB 2.0.2). Such a server keeps its MaxTransactSize as small,
/// and libsmb2 leaves 4 KiB of it to the other replies of the compound.
/// Past what the request carries, libsmb2 sends nothing and the open goes
/// on its own: one more round trip.
int _compoundRead(Smb2Client client, int length) {
  final max = smb2_get_max_read_size(client._ctx);
  final cap = max <= 0 || max >= firstRead + _compoundRoom
      ? firstRead
      : (max > 2 * _compoundRoom ? max - _compoundRoom : max);
  return length < cap ? length : cap;
}

/// What libsmb2 keeps of a MaxTransactSize for the replies of a compound
/// read other than its data.
const int _compoundRoom = 4096;

/// Reads up to [length] bytes of [path] at [offset] into [buf] with one
/// request (CREATE, READ and CLOSE in a compound), and returns the bytes
/// read and which file it was; null, having sent nothing or only a
/// CREATE that stopped on a link, when the call has to go through a handle.
(int, FileIdentity)? _readFileInto(
  Smb2Client client,
  String path,
  Pointer<Uint8> buf,
  int offset,
  int length,
) {
  final ctx = client._ctx;
  final (n, file) = using((arena) {
    final id = arena<smb2_file_identity>();
    final n = smb2_read_file(ctx, _path(path, arena), offset, buf, length, id);
    return (n, _identity(id.ref));
  });
  _lastStoppedOnLink = _stoppedOn(ctx, n);
  if (n == -_e2big || _lastStoppedOnLink) return null;
  if (n < 0) throw _error(ctx, 'Read failed', rc: n, path: path);
  if (n > length) throw _overrun('Read', n, length, path);
  debugFileCompounds++;
  return (n, file);
}

/// Opens [path] for reading and reads up to [length] bytes of it at
/// [offset] into the native buffer at [address] with one request (CREATE
/// and READ in a compound, the file left open), and returns the handle,
/// the bytes read and the size of the file when it was opened. Returns
/// null, having sent nothing or only a CREATE that stopped on a link, when
/// the open has to go on its own: more than one read request carries, too
/// few credits, or a link. With [shareDelete], other clients may delete or
/// rename the file while it is open.
@internal
(Smb2Handle, int, int)? openReadInto(
  Smb2Client client,
  String path,
  int address, {
  int offset = 0,
  required int length,
  bool shareDelete = false,
}) {
  client._ensureConnected();
  _checkRange(offset, length, path);
  final ctx = client._ctx;
  final (n, fh, size) = using((arena) {
    final fh = arena<Pointer<smb2fh>>();
    final size = arena<Uint64>();
    final n = smb2_open_read(
      ctx,
      _path(path, arena),
      shareDelete ? SMB2_OPEN_SHARE_DELETE : 0,
      offset,
      Pointer<Uint8>.fromAddress(address),
      length,
      fh,
      size,
    );
    return (n, fh.value, size.value);
  });
  _lastStoppedOnLink = _stoppedOn(ctx, n);
  if (n == -_e2big || _lastStoppedOnLink) return null;
  if (n < 0) throw _error(ctx, 'Open failed', rc: n, path: path);
  final handle = Smb2Handle._(client, fh, path);
  client._handles.add(handle);
  if (n > length) {
    client.closeHandle(handle);
    throw _overrun('Read', n, length, path);
  }
  debugFileCompounds++;
  return (handle, n, size);
}

/// Opens [path] for reading and reads up to [length] bytes of it from
/// [offset] into a native buffer of its own, no further than the size of
/// the file when it was opened, and returns the handle, left open, the
/// buffer's address and the bytes read (0 and 0 for none), and that size.
///
/// With [compound], the open brings the first part, [firstRead] at most,
/// in the same request (CREATE and READ in a compound), and the rest is
/// read through the handle; without it, or when one request cannot carry
/// that part (or the path is a link), the open goes on its own.
/// [shareDelete] is that of [openReadInto], for the compound alone.
@internal
(Smb2Handle, int, int, int) openReadNative(
  Smb2Client client,
  String path, {
  int offset = 0,
  required int length,
  bool compound = true,
  bool shareDelete = false,
}) {
  if (compound && length > 0) {
    final first = _compoundRead(client, length);
    final head = allocateBytes(first, 'the read', path);
    final (Smb2Handle, int, int)? opened;
    try {
      opened = openReadInto(
        client,
        path,
        head.address,
        offset: offset,
        length: first,
        shareDelete: shareDelete,
      );
    } catch (_) {
      malloc.free(head);
      rethrow;
    }
    if (opened != null) {
      final (handle, n, size) = opened;
      try {
        final want = _clamp(length, size - offset);
        // Fewer bytes than asked are the end of the file only when the
        // size says so: a short read goes on through the handle.
        if (n == 0 || n >= want) {
          final (address, got) = _fitted(head, n, first);
          return (handle, address, got, size);
        }
        final Pointer<Uint8> all;
        try {
          all = allocateBytes(want, 'the read', path);
        } catch (_) {
          malloc.free(head);
          rethrow;
        }
        all.asTypedList(n).setAll(0, head.asTypedList(n));
        malloc.free(head);
        try {
          final rest = readNativeInto(
            client,
            handle,
            (all + n).address,
            offset: offset + n,
            length: want - n,
          );
          return (handle, all.address, n + rest, size);
        } catch (_) {
          malloc.free(all);
          rethrow;
        }
      } catch (_) {
        client.closeHandle(handle);
        rethrow;
      }
    }
    malloc.free(head);
  }
  final (handle, size) = client.openFileWithSize(path);
  try {
    final (address, n) = client.readNative(
      handle,
      offset: offset,
      length: _clamp(length, size - offset),
    );
    return (handle, address, n, size);
  } catch (_) {
    client.closeHandle(handle);
    rethrow;
  }
}

/// Reads up to [length] bytes of [path] from [offset] as [openReadNative]
/// does, and closes the file: the buffer's address and the bytes read.
@internal
(int, int) readOpenedNative(
  Smb2Client client,
  String path, {
  int offset = 0,
  required int length,
  bool compound = true,
}) {
  final (handle, address, n, _) = openReadNative(
    client,
    path,
    offset: offset,
    length: length,
    compound: compound,
  );
  try {
    client.closeHandle(handle);
  } catch (_) {
    if (address != 0) malloc.free(Pointer<Uint8>.fromAddress(address));
    rethrow;
  }
  return (address, n);
}

/// [length], no more than the [left] bytes the file has from the offset
/// on (none when it ends before).
int _clamp(int length, int left) =>
    left <= 0 ? 0 : (length < left ? length : left);

/// Whether the last one-request call of this isolate stopped on a link:
/// the open after it goes on its own, which follows the link, rather than
/// in a compound that would stop on it again.
bool _lastStoppedOnLink = false;

/// [n] bytes read into [buf], a buffer of [length] bytes: freed when
/// empty, and moved into one of their size when they fill half of it or
/// less, as the list made of them counts only their bytes for the GC.
(int, int) _fitted(Pointer<Uint8> buf, int n, int length) {
  if (n == 0) {
    malloc.free(buf);
    return (0, 0);
  }
  if (n <= length ~/ 2) {
    final fit = malloc<Uint8>(n);
    fit.asTypedList(n).setAll(0, buf.asTypedList(n));
    malloc.free(buf);
    return (fit.address, n);
  }
  return (buf.address, n);
}

/// Writes [length] bytes from the native buffer at [address] to [path] at
/// [offset] with one request (CREATE, WRITE and CLOSE in a compound),
/// creating the file and, with [truncate], emptying it first, as
/// [Smb2Client.openFileWrite] does. Returns whether it did: false, having
/// sent nothing or only a CREATE that stopped on a link, or the server not
/// taking the write so, when the call has to go through a handle. The buffer stays the caller's.
@internal
bool writeFileOnce(
  Smb2Client client,
  String path,
  int address,
  int length, {
  int offset = 0,
  bool truncate = false,
}) => _writeOnce(
  client,
  path,
  address,
  length,
  offset: offset,
  flags: truncate ? SMB2_WRITE_FILE_TRUNCATE : 0,
);

/// Creates the file [path] with the [length] bytes of the native buffer at
/// [address], in one request as [writeFileOnce], and returns whether it did.
/// Fails with [Smb2ErrorType.alreadyExists] when something is there. The file
/// is there whole or not at all: nobody opens it before it is written, and
/// libsmb2 removes one whose write failed. Its last-modified time is
/// [modifiedUs], in microseconds after the Unix epoch, when given.
@internal
bool createFileOnce(
  Smb2Client client,
  String path,
  int address,
  int length, {
  int? modifiedUs,
}) => _writeOnce(
  client,
  path,
  address,
  length,
  flags: _createWhole,
  modifiedUs: modifiedUs ?? 0,
);

const int _statusInternalError = 0xC00000E5;

const int _createWhole = SMB2_WRITE_FILE_EXCLUSIVE | SMB2_WRITE_FILE_WHOLE;

bool _writeOnce(
  Smb2Client client,
  String path,
  int address,
  int length, {
  int offset = 0,
  required int flags,
  int modifiedUs = 0,
}) {
  client._ensureConnected();
  _checkRange(offset, length, path);
  final ctx = client._ctx;
  final max = smb2_get_max_write_size(ctx);
  if (length == 0 || (max > 0 && length > max)) return false;
  final n = using(
    (arena) => smb2_write_file2(
      ctx,
      _path(path, arena),
      flags,
      offset,
      Pointer<Uint8>.fromAddress(address),
      length,
      modifiedUs,
      arena<Uint64>(),
    ),
  );
  if (n == -_e2big || _stoppedOn(ctx, n)) {
    return false;
  }
  if (n < 0) {
    final e = _error(ctx, 'Write failed', rc: n, path: path);
    // Windows fills the gap before a write far past the end of the file, and
    // does not do that in the middle of a compound: a handle can.
    if (offset > 0 && e.ntStatus == _statusInternalError) return false;
    throw e;
  }
  if (n > length) throw _overrun('Write', n, length, path);
  debugFileCompounds++;
  // A short write is written again through a handle, which repeats the same
  // bytes at the same offsets and goes on with the rest.
  return n == length;
}

/// Reads up to [length] bytes of [path] from [offset]: in one request
/// (CREATE, READ, CLOSE) when one read carries them. Else the open brings
/// the first part, and no read goes past the size it gave: one more would
/// only learn that the file ends. Returns the buffer's address and the bytes
/// read.
@internal
(int, int) readRangeNative(
  Smb2Client client,
  String path, {
  required int offset,
  required int length,
}) {
  final once = readFileOnce(client, path, offset: offset, length: length);
  if (once != null) return (once.$1, once.$2);
  return readOpenedNative(
    client,
    path,
    offset: offset,
    length: length,
    compound: !_lastStoppedOnLink,
  );
}

/// The first read of a whole file: all of a small one in one request, and
/// a larger one's first part, which the rest is read after. Under 1 MiB by
/// 64 KiB: libsmb2 refuses a compound read whose replies would not fit in
/// a MaxTransactSize of 1 MiB with room to spare, which ksmbd negotiates.
@internal
const int firstRead = 1024 * 1024 - 64 * 1024;

/// Reads the whole file at [path] into a native buffer of its own, and
/// returns its address and length (0 and 0 for an empty file): in one
/// request when it fits in [firstRead]; else in two when the rest fits in
/// one request too, the second one reading it at its offset; else the
/// second request opens the file with the next part and the rest is read
/// through that handle. As far as the file goes when the first request
/// sees it; one that is replaced before the second is read again from the
/// start, through one handle.
@internal
(int, int) readFileNative(Smb2Client client, String path) {
  final first = _compoundRead(client, firstRead);
  final once = readFileOnce(client, path, length: first);
  if (once == null) {
    return readOpenedNative(
      client,
      path,
      length: _maxLength,
      compound: !_lastStoppedOnLink,
    );
  }
  final (address, n, file) = once;
  // readFileOnce reads as far as the file goes: fewer bytes are its end.
  if (n < first || file.size <= n) return (address, n);
  return _readFileRest(client, path, address, n, file);
}

/// The rest of the whole file at [path], which was [file] when its first
/// request saw it, after the [n] bytes of that request in the buffer at
/// [address], which this takes over: freed, or moved into the buffer it
/// returns, with the bytes read in all, as [readFileNative] does.
(int, int) _readFileRest(
  Smb2Client client,
  String path,
  int address,
  int n,
  FileIdentity file,
) {
  try {
    return _readSameRest(client, path, address, n, file);
  } on _Replaced {
    return readOpenedNative(client, path, length: _maxLength);
  }
}

/// [_readFileRest], or [_Replaced] when [path] leads to another file.
(int, int) _readSameRest(
  Smb2Client client,
  String path,
  int address,
  int n,
  FileIdentity file,
) {
  final size = file.size;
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
    var got = n;
    // The rest in one more request when one carries it: a count past that
    // libsmb2 refuses, and one past 4 GiB would not reach it whole.
    final rest = size - got;
    final more = rest == _compoundRead(client, rest)
        ? _readFileInto(client, path, all + got, got, rest)
        : null;
    if (more != null) {
      _sameFile(file, more.$2);
      got += more.$1;
      // No bytes: the file ended first. Fewer than asked: a short read,
      // whose rest comes through a handle.
      if (more.$1 == 0 || got >= size) return (all.address, got);
      got += _readOnHandle(client, path, file, all + got, got, size - got);
      return (all.address, got);
    }
    final opened = openReadInto(
      client,
      path,
      (all + got).address,
      offset: got,
      length: _compoundRead(client, size - got),
    );
    if (opened == null) {
      got += _readOnHandle(client, path, file, all + got, got, size - got);
      return (all.address, got);
    }
    final (h, m, _) = opened;
    try {
      _sameFile(file, identityOf(h));
      got += m;
      if (m == 0 || got >= size) return (all.address, got);
      got += readNativeInto(
        client,
        h,
        (all + got).address,
        offset: got,
        length: size - got,
      );
      return (all.address, got);
    } finally {
      client.closeHandle(h);
    }
  } catch (_) {
    malloc.free(all);
    rethrow;
  }
}

/// The largest read of a whole file: as far as it goes.
const int _maxLength = 0x7FFFFFFFFFFFFFFF;

/// What a [BatchCall] did: the indexes of the paths it did not change, each
/// with the errno of its failure in the numbering of the platform (a call of
/// their own tells the rest), and the bytes of all the files it copied.
@internal
typedef BatchAnswer = ({Map<int, int> left, int copied});

/// One change to each of many paths, as smb2_batch() takes it, and for a
/// copy the temporary file and the target of each.
@internal
final class BatchCall {
  final int _op;
  final int _flags;

  /// The paths changed, or copied.
  final List<String> paths;
  final List<String>? _parts;
  final List<String>? _targets;

  /// Deletes the files [paths].
  const BatchCall.delete(this.paths)
    : _op = SMB2_BATCH_UNLINK,
      _flags = 0,
      _parts = null,
      _targets = null;

  /// Removes the empty directories [paths].
  const BatchCall.rmdir(this.paths)
    : _op = SMB2_BATCH_RMDIR,
      _flags = 0,
      _parts = null,
      _targets = null;

  /// Creates the directories [paths].
  const BatchCall.mkdir(this.paths)
    : _op = SMB2_BATCH_MKDIR,
      _flags = 0,
      _parts = null,
      _targets = null;

  /// Copies the files [paths] on the server, each to the new file [parts],
  /// which is then renamed to [targets], or removed when that fails.
  const BatchCall.copy(
    this.paths,
    List<String> parts,
    List<String> targets, {
    required bool overwrite,
  }) : _op = SMB2_BATCH_COPY,
       _flags = SMB2_BATCH_COPIED | (overwrite ? SMB2_BATCH_REPLACE : 0),
       _parts = parts,
       _targets = targets;

  static Pointer<Pointer<Char>> _names(List<String>? paths, Arena arena) {
    if (paths == null) return nullptr;
    final names = arena<Pointer<Char>>(paths.length);
    for (var i = 0; i < paths.length; i++) {
      names[i] = _path(paths[i], arena);
    }
    return names;
  }

  /// What the [status] of the [paths] says: 0, the bytes of a copy, or a
  /// negative errno.
  BatchAnswer _answer(Pointer<Int> status) {
    final left = <int, int>{};
    var copied = 0;
    for (var i = 0; i < paths.length; i++) {
      final rc = status[i];
      if (rc < 0) {
        left[i] = -rc;
      } else {
        copied += rc;
      }
    }
    return (left: left, copied: copied);
  }

  /// Makes the changes, [window] in flight at most. Throws when the
  /// connection fails: nothing says then which it made.
  BatchAnswer run(Smb2Client client, {required int window}) {
    client._ensureConnected();
    final ctx = client._ctx;
    return using((arena) {
      final status = arena<Int>(paths.length);
      final rc = smb2_batch(
        ctx,
        _op,
        _flags,
        _names(paths, arena),
        _names(_parts, arena),
        _names(_targets, arena),
        paths.length,
        window,
        status,
      );
      if (rc < 0) throw _error(ctx, 'Batch failed', rc: rc);
      return _answer(status);
    });
  }
}

/// Sends an echo that times out after [seconds], or the client's own
/// timeout when shorter; the requests after it have the client's again.
/// A [patient] one is still waited for past that while the reply to an
/// older request is arriving.
@internal
void echoWithin(Smb2Client client, int seconds, {bool patient = false}) {
  client._ensureConnected();
  _within(client, seconds, client.echo, patient: patient);
}

/// Runs [body], whose requests expire after [seconds], or the client's own
/// timeout when shorter, even while the reply to an older request is still
/// arriving unless [patient].
T _within<T>(
  Smb2Client client,
  int seconds,
  T Function() body, {
  bool patient = false,
}) {
  final own = client._timeoutSeconds;
  smb2_set_timeout(client._ctx, own > 0 && own < seconds ? own : seconds);
  smb2_set_strict_timeout(client._ctx, patient ? 0 : 1);
  try {
    return body();
  } finally {
    if (client._ctx != nullptr) {
      smb2_set_timeout(client._ctx, own);
      smb2_set_strict_timeout(client._ctx, 0);
    }
  }
}

/// Closes [client]'s socket and frees the connection without a request to
/// the server: for a line that answers nothing, where each would wait for
/// its timeout.
@internal
void dropConnection(Smb2Client client) => client._disconnect(logoff: false);

/// Closes [handle], whose file was written whole, and fails when the server
/// says only now that it could not keep the data it had taken. After a
/// network failure the file goes with the connection, which the next call
/// finds.
@internal
void closeWritten(Smb2Client client, Smb2Handle handle) {
  final e = _closeFailure(client, handle);
  if (e != null && !e.isNetworkFailure) throw e;
}

/// Closes [handle], and fails only when the close was cut short (see
/// [interruptible]): the server still makes it.
@internal
void closeQuietly(Smb2Client client, Smb2Handle handle) {
  final e = _closeFailure(client, handle);
  if (e != null && e.isCancelled) throw e;
}

/// Closes [handle], and returns why it failed, or null.
Smb2Exception? _closeFailure(Smb2Client client, Smb2Handle handle) {
  if (handle.isClosed) return null;
  client._owned(handle);
  final ctx = client._ctx;
  final fh = handle._fh;
  handle._fh = nullptr;
  client._handles.remove(handle);
  if (ctx == nullptr) return null;
  final rc = smb2_close(ctx, fh);
  if (rc >= 0) return null;
  return _error(ctx, 'Close failed', rc: rc, path: handle.path);
}

/// Closes [handle], which nobody waits for, within [seconds] and not the
/// client's timeout, as the calls queued behind it wait too. When the
/// server does not answer it nor an echo, the connection is closed, so
/// those calls fail at once instead of waiting in turn.
@internal
void closeUnawaited(Smb2Client client, Smb2Handle handle, int seconds) {
  if (handle.isClosed) return;
  client._owned(handle);
  final ctx = client._ctx;
  final fh = handle._fh;
  final rc = _within(client, seconds, () {
    handle._fh = nullptr;
    client._handles.remove(handle);
    return smb2_close(ctx, fh);
  });
  if (rc >= 0 || !_error(ctx, 'Close failed', rc: rc).isNetworkFailure) return;
  try {
    echoWithin(client, seconds);
  } on Smb2Exception {
    smb2_close_context(ctx);
  }
}

/// Runs [body] with [fd] able to interrupt the sync calls it makes: once
/// [token] comes on [fd], the call in progress fails with a
/// [Smb2ErrorType.cancelled] error and the connection stays up; its
/// requests complete without it.
@internal
T interruptible<T>(Smb2Client client, int fd, int token, T Function() body) {
  smb2SetInterruptFd(client._ctx, fd, token);
  try {
    return body();
  } finally {
    if (client._ctx != nullptr) smb2SetInterruptFd(client._ctx, -1, 0);
  }
}
