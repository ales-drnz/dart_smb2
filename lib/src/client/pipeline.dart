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
  final Map<int, _Completion> _waiting = {};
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

  /// The largest write the server accepts in one request; 0 when it did not
  /// say.
  int get maxWriteSize => smb2_get_max_write_size(_client._ctx);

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
      done(ctx, status, data);
    } catch (_) {}
  }

  int _register(_Completion done) {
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
  ) => _io(handle, buf, count, offset, done, write: false);

  /// Queues a write of [count] bytes of [buf] to [handle] at [offset].
  /// [done] gets the bytes written, which may be fewer than [count] as for
  /// [read], or the failure. libsmb2 sends the bytes from [buf] itself: it
  /// must stay as it is until [done] is called.
  ///
  /// Throws when the write cannot be queued; [done] is never called then.
  void write(
    Smb2Handle handle,
    Pointer<Uint8> buf,
    int count,
    int offset,
    void Function(int n, Smb2Exception? error) done,
  ) => _io(handle, buf, count, offset, done, write: true);

  void _io(
    Smb2Handle handle,
    Pointer<Uint8> buf,
    int count,
    int offset,
    void Function(int n, Smb2Exception? error) done, {
    required bool write,
  }) {
    final what = write ? 'Write' : 'Read';
    final fh = _client._live(handle);
    final id = _register((ctx, status, _) {
      if (status < 0) {
        done(0, _replyError(ctx, '$what failed', status, handle.path));
      } else if (status > count) {
        done(0, _overrun(what, status, count, handle.path));
      } else {
        done(status, null);
      }
    });
    final rc = (write ? smb2_pwrite_async : smb2_pread_async)(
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
      throw _error(_client._ctx, '$what failed', rc: rc, path: handle.path);
    }
  }

  /// Queues the stat of [path]; [done] gets it or the failure. Throws when
  /// it cannot be queued, and [done] is never called then.
  void stat(String path, void Function(Smb2Stat?, Smb2Exception?) done) {
    _client._ensureConnected();
    final st = calloc<smb2_stat_64>();
    _queue(
      path,
      (ctx, status, _) {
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
      (ctx, status, _) {
        try {
          if (status < 0) {
            done(null, _replyError(ctx, 'Statvfs failed', status, path));
            return;
          }
          done(_statVfs(out.ref), null);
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
    final id = _register((ctx, status, _) {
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

  /// Queues the request [send] makes for [path], with the name in an arena
  /// (libsmb2 encodes it into the request as it queues it), and [done] for
  /// its callback. [release] frees what the request was given when the
  /// callback never runs. Throws when it cannot be queued; with [decline],
  /// returns false instead when libsmb2 answers -E2BIG: one request cannot
  /// carry the call, and nothing was sent.
  bool _queue(
    String path,
    _Completion done,
    int Function(Pointer<Char> name, int id) send,
    void Function() release,
    String what, {
    bool decline = false,
  }) {
    final int rc;
    final int id;
    try {
      (rc, id) = using((arena) {
        final name = _path(path, arena);
        final id = _register(done);
        return (send(name, id), id);
      });
    } catch (_) {
      release();
      rethrow;
    }
    if (rc >= 0) return true;
    // Not queued: the callback never runs, unless it already has.
    if (_waiting.remove(id) != null) release();
    if (decline && rc == -_e2big) return false;
    throw _error(_client._ctx, what, rc: rc, path: path);
  }

  /// Queues the creation of the file [path] with the [length] bytes of [buf],
  /// as [createFileOnce] makes it, dated [modifiedUs]; [done] gets the failure or null. Returns
  /// false, with nothing sent, when one request cannot carry it; throws when
  /// it cannot be queued. [done] is never called then. [buf] must stay as it
  /// is until [done] is called.
  bool create(
    String path,
    Pointer<Uint8> buf,
    int length,
    int? modifiedUs,
    void Function(Smb2Exception?) done,
  ) {
    _client._ensureConnected();
    final max = maxWriteSize;
    if (length == 0 || (max > 0 && length > max)) return false;
    return _queue(
      path,
      (ctx, status, _) {
        if (status == length) debugFileCompounds++;
        done(
          status < 0
              ? _replyError(ctx, 'Write failed', status, path)
              : status != length
              ? Smb2Exception(
                  'The server wrote $status of $length bytes',
                  type: Smb2ErrorType.io,
                  path: path,
                )
              : null,
        );
      },
      (name, id) => smb2_write_file2_async(
        _client._ctx,
        name,
        _createWhole,
        0,
        buf,
        length,
        modifiedUs ?? 0,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      _noRelease,
      'Write failed',
      decline: true,
    );
  }

  /// Queues [call], [window] of its changes in flight at most; [done] gets
  /// what [BatchCall.run] returns, or the failure of the connection. Throws
  /// when it cannot be queued, and [done] is never called then.
  void batch(
    BatchCall call,
    void Function(BatchAnswer? answer, Smb2Exception? error) done, {
    required int window,
  }) {
    _client._ensureConnected();
    _queue(
      call.paths.first,
      (ctx, status, data) => status < 0
          ? done(null, _replyError(ctx, 'Batch failed', status, null))
          : done(
              call._answer(data.cast<smb2_batch_cb_data>().ref.status),
              null,
            ),
      (_, id) => using(
        (arena) => smb2_batch_async(
          _client._ctx,
          call._op,
          call._flags,
          BatchCall._names(call.paths, arena),
          BatchCall._names(call._parts, arena),
          BatchCall._names(call._targets, arena),
          call.paths.length,
          window,
          _callback.nativeFunction,
          Pointer<Void>.fromAddress(id),
        ),
      ),
      _noRelease,
      'Batch failed',
    );
  }

  /// Queues the listing of the directory [path]; [done] gets it, with the
  /// file ids of its `.` and `..` entries as [listDirectoryIds] has them,
  /// or the failure. Throws when it cannot be queued, and [done] is never
  /// called then.
  ///
  /// libsmb2 sends the open, the queries and the close in one compound,
  /// and asks again by itself for a listing that does not fit: the callback
  /// comes once, with the whole of it, which it reads and frees there. No
  /// request goes out for that, and libsmb2 no longer touches the listing
  /// once its callback runs.
  void list(
    String path,
    void Function((int, int, List<Smb2DirEntry>)?, Smb2Exception?) done,
  ) {
    _client._ensureConnected();
    _queue(
      path,
      (ctx, status, data) {
        if (status < 0) {
          done(null, _replyError(ctx, 'Cannot list directory', status, path));
          return;
        }
        final dir = data.cast<smb2dir>();
        final (int, int, List<Smb2DirEntry>) entries;
        try {
          entries = _entries(ctx, dir);
        } catch (e) {
          // A name that is not UTF-8, say: the answer must come all the
          // same, as from a sync listing that throws it.
          done(
            null,
            e is Smb2Exception
                ? e
                : Smb2Exception('Unexpected worker error: $e', cause: e),
          );
          return;
        } finally {
          smb2_closedir(ctx, dir);
        }
        done(entries, null);
      },
      (name, id) => smb2_opendir_async(
        _client._ctx,
        name,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      _noRelease,
      'Cannot list directory',
    );
  }

  /// Queues the open of [path] for reading. [done] gets the handle, a
  /// client's handle as one [Smb2Client.openFile] returns, or the failure.
  /// libsmb2 follows a link, as smb2_open() does. Throws when it cannot be
  /// queued, and [done] is never called then. With [shareDelete], other
  /// clients may delete or rename the file while it is open.
  void open(
    String path,
    void Function(Smb2Handle?, Smb2Exception?) done, {
    bool shareDelete = false,
  }) {
    _client._ensureConnected();
    _queue(
      path,
      (ctx, status, data) {
        if (status < 0 || data == nullptr) {
          done(null, _replyError(ctx, 'Open failed', status, path));
          return;
        }
        final handle = Smb2Handle._(_client, data.cast(), path);
        _client._handles.add(handle);
        done(handle, null);
      },
      (name, id) => smb2_open2_async(
        _client._ctx,
        name,
        _flags.rdonly,
        shareDelete ? SMB2_OPEN_SHARE_DELETE : 0,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      _noRelease,
      'Open failed',
    );
  }

  /// Queues the close of [handle], which is closed from here on as after
  /// [Smb2Client.closeHandle]: [Smb2Client.disconnect] no longer closes
  /// it. [done] gets null once the server has closed the file, or the
  /// failure; libsmb2 frees the native handle after it, either way. Throws
  /// when it cannot be queued: the handle is then open again, and the
  /// client's, which closes it when it disconnects.
  ///
  /// No read of [handle] may be in flight: its reply writes to the native
  /// handle this frees.
  void close(Smb2Handle handle, void Function(Smb2Exception?) done) {
    final fh = _client._live(handle);
    final ctx = _client._ctx;
    final id = _register((ctx, status, _) {
      done(
        status < 0
            ? _replyError(ctx, 'Close failed', status, handle.path)
            : null,
      );
    });
    handle._fh = nullptr;
    _client._handles.remove(handle);
    final rc = smb2_close_async(
      ctx,
      fh,
      _callback.nativeFunction,
      Pointer<Void>.fromAddress(id),
    );
    if (rc < 0 && _waiting.remove(id) != null) {
      // Not queued: libsmb2 keeps the native handle as it was.
      handle._fh = fh;
      _client._handles.add(handle);
      throw _error(ctx, 'Close failed', rc: rc, path: handle.path);
    }
  }

  /// Closes [handle] with nobody waiting for the reply: a file the caller
  /// will never hear of. One that cannot be queued is the client's again.
  void _closeQuietly(Smb2Handle handle) {
    try {
      close(handle, (_) {});
    } on Smb2Exception {
      // Closed when the client disconnects.
    }
  }

  /// Queues CREATE, READ and CLOSE in one compound: [count] bytes of
  /// [path] at [offset] into [buf]. [done] gets the bytes read and which
  /// file it was, or the failure, or `link` when the
  /// path is a symbolic link the compound stops on (which an open
  /// follows). Returns false, with nothing sent, when one request cannot
  /// carry the read; throws when it cannot be queued. [done] is never
  /// called then, and [release] has run: it frees [buf] unless the caller
  /// keeps it.
  bool _readFileAsync(
    String path,
    int offset,
    Pointer<Uint8> buf,
    int count,
    void Function(int n, FileIdentity? file, Smb2Exception? error, {bool link})
    done, {
    void Function()? release,
  }) => _queue(
    path,
    (ctx, status, data) {
      if (status < 0) {
        if (_stoppedOn(ctx, status)) {
          done(0, null, null, link: true);
        } else {
          done(0, null, _replyError(ctx, 'Read failed', status, path));
        }
        return;
      }
      if (status > count) {
        done(0, null, _overrun('Read', status, count, path));
        return;
      }
      debugFileCompounds++;
      final read = data.cast<smb2_read_file_cb_data>().ref;
      done(status, _identity(read.identity), null);
    },
    (name, id) => smb2_read_file_async(
      _client._ctx,
      name,
      offset,
      buf,
      count,
      _callback.nativeFunction,
      Pointer<Void>.fromAddress(id),
    ),
    release ?? () => malloc.free(buf),
    'Read failed',
    decline: true,
  );

  /// Queues the read of [length] bytes of [path] from [offset] into [buf],
  /// with the open and the close of the file in the same request: what
  /// [readFile] left of a file, when one more request carries it. [done] is
  /// as that of [openReadInto], with which file it was for a handle.
  ///
  /// Returns false, with nothing sent, when one request cannot carry it;
  /// throws when it cannot be queued. [done] is never called then. [buf]
  /// stays the caller's, and must stay as it is until [done] is called.
  bool readInto(
    String path,
    int offset,
    Pointer<Uint8> buf,
    int length,
    void Function(int n, FileIdentity? file, Smb2Exception? error, {bool link})
    done,
  ) {
    _client._ensureConnected();
    if (length != _compoundRead(_client, length)) return false;
    return _readFileAsync(path, offset, buf, length, done, release: _noRelease);
  }

  /// Queues the read of [length] bytes of [path] from [offset], as
  /// [readFileOnce] makes it, into a buffer of its own: [done] gets its
  /// address and the bytes read (fewer only when the file ends first; 0
  /// and 0 for none), or the failure. Returns false, with nothing sent,
  /// when one request cannot carry it (the caller reads it sync); throws
  /// when it cannot be queued. [done] is never called then.
  ///
  /// What the compound cannot finish goes on sync, through a handle: a
  /// link, and the rest of a short read. Those run in what [done] hands to
  /// [later], outside libsmb2's callbacks, where a sync call may not run.
  bool readRange(
    String path,
    int offset,
    int length,
    void Function((int, int)?, Smb2Exception?) done,
    void Function(void Function() work) later,
  ) {
    _client._ensureConnected();
    _checkRange(offset, length, path);
    final max = maxReadSize;
    if (length == 0 || (max > 0 && length > max)) return false;
    final buf = allocateBytes(length, 'the read', path);
    // Freed by the call when nothing is queued.
    return _readFileAsync(path, offset, buf, length, (
      n,
      file,
      e, {
      link = false,
    }) {
      if (link) {
        malloc.free(buf);
        later(
          () => _settle(
            done,
            () => readOpenedNative(
              _client,
              path,
              offset: offset,
              length: length,
              compound: false,
            ),
          ),
        );
        return;
      }
      if (e != null) {
        malloc.free(buf);
        done(null, e);
        return;
      }
      // A legal short read is not the end of the file: the rest comes
      // through a handle, as in readFileOnce.
      final end = _clamp(length, file!.size - offset);
      if (n > 0 && n < end) {
        later(
          () => _settle(done, () {
            try {
              final rest = _readOnHandle(
                _client,
                path,
                file,
                buf + n,
                offset + n,
                end - n,
              );
              return _fitted(buf, n + rest, length);
            } on _Replaced {
              malloc.free(buf);
              return readOpenedNative(
                _client,
                path,
                offset: offset,
                length: length,
              );
            } catch (_) {
              malloc.free(buf);
              rethrow;
            }
          }),
        );
        return;
      }
      done(_fitted(buf, n, length), null);
    });
  }

  /// Queues the read of the whole file at [path], as [readFileNative]
  /// makes it: [done] gets the address of a buffer of its own and the
  /// bytes read (0 and 0 for an empty file), or the failure. Returns false,
  /// with nothing sent, when one request cannot carry the first part;
  /// throws when it cannot be queued. [done] is never called then.
  ///
  /// The first part goes async. A file it holds whole answers from the
  /// callback. Of a larger one, or after a short read, [more] gets in the
  /// callback the buffer, which it takes over, the bytes in it and which
  /// file it was: the caller reads the rest, and [done] is never called.
  /// A link goes on sync, in what [done] hands to [later], as [readRange].
  bool readFile(
    String path,
    void Function((int, int)?, Smb2Exception?) done,
    void Function(void Function() work) later, {
    required void Function(int address, int n, FileIdentity file) more,
  }) {
    _client._ensureConnected();
    final first = _compoundRead(_client, firstRead);
    final buf = allocateBytes(first, 'the read', path);
    // Freed by the call when nothing is queued.
    return _readFileAsync(path, 0, buf, first, (n, file, e, {link = false}) {
      if (link) {
        malloc.free(buf);
        later(
          () => _settle(
            done,
            () => readOpenedNative(
              _client,
              path,
              length: _maxLength,
              compound: false,
            ),
          ),
        );
        return;
      }
      if (e != null) {
        malloc.free(buf);
        done(null, e);
        return;
      }
      // No bytes are the end of the file, whatever its size said.
      if (n == 0 || file!.size <= n) {
        done(_fitted(buf, n, first), null);
        return;
      }
      more(buf.address, n, file);
    });
  }

  /// Queues the open of [path] for reading with the read of up to [length]
  /// bytes of it from [offset] into [buf] (CREATE and READ in a compound,
  /// the file left open), no more than one request carries ([firstRead]).
  /// [done] gets the handle, a client's handle as one [Smb2Client.openFile]
  /// returns, the bytes asked for, those read and the size of the file; or
  /// the failure, with no file left open; or `link` when the path is a
  /// symbolic link the compound stops on.
  ///
  /// Returns false, with nothing sent, when one request cannot carry it;
  /// throws when it cannot be queued. [done] is never called then. [buf]
  /// stays the caller's, and must stay as it is until [done] is called.
  /// With [shareDelete], other clients may delete or rename the file while
  /// it is open.
  bool openReadInto(
    String path,
    int offset,
    Pointer<Uint8> buf,
    int length,
    void Function(OpenedInto?, Smb2Exception?, {bool link}) done, {
    bool shareDelete = false,
  }) {
    _client._ensureConnected();
    final first = _compoundRead(_client, length);
    return _queue(
      path,
      (ctx, status, data) {
        if (status < 0) {
          _stoppedOn(ctx, status)
              ? done(null, null, link: true)
              : done(null, _replyError(ctx, 'Open failed', status, path));
          return;
        }
        final opened = data.cast<smb2_open_read_cb_data>().ref;
        if (opened.fh == nullptr) {
          done(null, _replyError(ctx, 'Open failed', -1, path));
          return;
        }
        final handle = Smb2Handle._(_client, opened.fh, path);
        _client._handles.add(handle);
        final size = opened.end_of_file;
        if (status > first) {
          _closeQuietly(handle);
          done(null, _overrun('Read', status, first, path));
          return;
        }
        debugFileCompounds++;
        done((handle: handle, asked: first, n: status, size: size), null);
      },
      (name, id) => smb2_open_read_async(
        _client._ctx,
        name,
        shareDelete ? SMB2_OPEN_SHARE_DELETE : 0,
        offset,
        buf,
        first,
        _callback.nativeFunction,
        Pointer<Void>.fromAddress(id),
      ),
      _noRelease,
      'Open failed',
      decline: true,
    );
  }

  /// Queues the open of [path] for reading with [length] bytes of it from
  /// [offset], the first part read in the same request (CREATE and READ
  /// in a compound, the file left open), as [openReadNative] makes it.
  ///
  /// [done] gets the handle, a client's handle as one [Smb2Client.openFile]
  /// returns; the address of a buffer of its own with the bytes read
  /// first; their count, `n`; and
  /// `want`, the bytes the buffer is for: as many as [length], no further
  /// than that size. With `n` short of `want`, the caller reads the rest
  /// into the buffer after them, through the handle; else `want` is `n`.
  /// Or the failure, with no file left open.
  ///
  /// Returns false, with nothing sent, when one request cannot carry the
  /// first part; throws when it cannot be queued. [done] is never called
  /// then. A link goes on sync, as [readRange]. With [shareDelete], other
  /// clients may delete or rename the file while it is open.
  bool openRead(
    String path,
    int offset,
    int length,
    void Function(OpenedRead?, Smb2Exception?) done,
    void Function(void Function() work) later, {
    bool shareDelete = false,
  }) {
    _client._ensureConnected();
    _checkRange(offset, length, path);
    if (length == 0) return false;
    final first = _compoundRead(_client, length);
    final head = allocateBytes(first, 'the read', path);
    var queued = false;
    try {
      return queued = openReadInto(path, offset, head, first, (
        opened,
        e, {
        link = false,
      }) {
        if (link) {
          malloc.free(head);
          later(
            () => _settle(done, () {
              final (h, address, n, _) = openReadNative(
                _client,
                path,
                offset: offset,
                length: length,
                compound: false,
              );
              return (handle: h, address: address, n: n, want: n);
            }),
          );
          return;
        }
        if (opened == null) {
          malloc.free(head);
          done(null, e);
          return;
        }
        final (:handle, asked: _, :n, :size) = opened;
        // Fewer bytes than asked are the end of the file only when the size
        // says so: a short read goes on through the handle.
        final want = _clamp(length, size - offset);
        if (n == 0 || n >= want) {
          final (address, got) = _fitted(head, n, first);
          done((handle: handle, address: address, n: got, want: got), null);
          return;
        }
        final Pointer<Uint8> all;
        try {
          all = allocateBytes(want, 'the read', path);
        } on Smb2Exception catch (e) {
          malloc.free(head);
          _closeQuietly(handle);
          done(null, e);
          return;
        }
        all.asTypedList(n).setAll(0, head.asTypedList(n));
        malloc.free(head);
        done((handle: handle, address: all.address, n: n, want: want), null);
      }, shareDelete: shareDelete);
    } finally {
      if (!queued) malloc.free(head);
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
    if (smb2GetFd(ctx) < 0) {
      // A sync call lost the connection, and libsmb2 closed it: nothing
      // answers a request queued since, and polling no socket would only
      // wait for its timeout, or for ever without one.
      throw const Smb2Exception(
        'Not connected to a server',
        type: Smb2ErrorType.connection,
      );
    }
    final polled = pollSocketAndWake(
      smb2GetFd(ctx),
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

/// What a callback of [Smb2Pipeline] is given: the context, the status
/// and the command's data.
typedef _Completion =
    void Function(Pointer<smb2_context> ctx, int status, Pointer<Void> data);

/// What [Smb2Pipeline.openReadInto] opened and read.
@internal
typedef OpenedInto = ({Smb2Handle handle, int asked, int n, int size});

/// What [Smb2Pipeline.openRead] opened and read.
@internal
typedef OpenedRead = ({Smb2Handle handle, int address, int n, int want});

void _noRelease() {}

/// Runs [work], a sync call outside the callbacks, and hands [done] its
/// result or its failure.
void _settle<T>(void Function(T?, Smb2Exception?) done, T Function() work) {
  final T value;
  try {
    value = work();
  } on Smb2Exception catch (e) {
    done(null, e);
    return;
  } catch (e) {
    done(null, Smb2Exception('Unexpected worker error: $e', cause: e));
    return;
  }
  done(value, null);
}

/// The failure an async callback reports with [status], a negative errno.
/// The context's NT status is the reply's: libsmb2 sets it before the
/// callback. A shutdown (the connection failed, or the context went away)
/// is a lost connection. A timeout has no reply, and the context's message
/// may be of another request that expired with it, such as an echo.
Smb2Exception _replyError(
  Pointer<smb2_context> ctx,
  String what,
  int status,
  String? path,
) {
  final ntStatus = smb2_get_nterror(ctx) & 0xFFFFFFFF;
  if (ntStatus == _statusShutdown) {
    return Smb2Exception(
      '$what: the connection was lost',
      type: Smb2ErrorType.connection,
      path: path,
    );
  }
  if (ntStatus == _statusIoTimeout) {
    return Smb2Exception(
      '$what: the request timed out',
      type: Smb2ErrorType.timeout,
      ntStatus: ntStatus,
      errno: nterror_to_errno(ntStatus),
      path: path,
    );
  }
  return _error(ctx, what, rc: status, path: path);
}

/// SMB2_STATUS_SHUTDOWN, libsmb2's own status for a request it ends
/// because the connection or the context is going away.
const int _statusShutdown = 0xFFFFFFFF;

/// STATUS_IO_TIMEOUT, which libsmb2 gives a request that expired.
const int _statusIoTimeout = 0xC00000B5;
