// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Synchronous SMB2/3 client over libsmb2's sync API.
///
/// The only Dart layer above the generated bindings
/// (`lib/src/ffi/libsmb2.g.dart`): the context lifecycle, path validation,
/// error classification, open flags and the read/write loops.
///
/// @docImport 'pool/pool.dart';
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'ffi/allocate.dart';
import 'ffi/async_calls.dart';
import 'ffi/libc_family.dart';
import 'ffi/libsmb2.g.dart';
import 'ffi/poll.dart';
import 'ffi/socket_fd.dart';
import 'ffi/wake.dart';
import 'ffi/webos.dart';
import 'libsmb2_release.dart';
import 'pool/file_identity.dart';
import 'smb2_error_type.dart';
import 'smb2_exception.dart';
import 'smb2_types.dart';

part 'client/context.dart';
part 'client/marshal.dart';
part 'client/native_errors.dart';
part 'client/open_flags.dart';
part 'client/pipeline.dart';
part 'client/pool_io.dart';
part 'client/watcher.dart';

/// A file opened on a [Smb2Client].
///
/// Returned by [Smb2Client.openFile], [Smb2Client.openFileWithSize] and
/// [Smb2Client.openFileWrite], and passed back to the handle methods of
/// the same client. After [Smb2Client.closeHandle] or
/// [Smb2Client.disconnect] it is closed: closing it again does nothing, and
/// any other use throws a [Smb2Exception] of type [Smb2ErrorType.state].
///
/// {@category Synchronous client}
final class Smb2Handle {
  final Smb2Client _client;
  Pointer<smb2fh> _fh;

  /// The share-relative path the handle was opened for.
  final String path;

  Smb2Handle._(this._client, this._fh, this.path);

  /// Whether the handle has been closed.
  bool get isClosed => _fh == nullptr;
}

/// SMB2/3 client on libsmb2's synchronous API.
///
/// Every call blocks until the server answers, so run the client inside an
/// isolate of your own — or use [Smb2Pool], which runs clients in worker
/// isolates and is the recommended entry point.
///
/// ```dart
/// final client = Smb2Client()
///   ..connect(
///     host: '192.168.1.10',
///     share: 'Music',
///     user: 'alice',
///     password: 'secret',
///   );
/// try {
///   final entries = client.listDirectory('');
/// } finally {
///   client.disconnect();
/// }
/// ```
///
/// {@category Synchronous client}
final class Smb2Client implements Finalizable {
  Pointer<smb2_context> _ctx = nullptr;
  final Set<Smb2Handle> _handles = {};

  /// The request timeout in whole seconds, as libsmb2 counts it (0: none).
  int _timeoutSeconds = 0;

  /// The session of a lost connection that the next [connect] closes on the
  /// server: see [replaceSession].
  int _lostSession = 0;

  /// The watchers by id, and the callback libsmb2 calls with their
  /// notifications: created by the first [watch], closed by [disconnect],
  /// after the context that may still call it is gone.
  final Map<int, Smb2Watcher> _watchers = {};
  NativeCallable<_NotifyCallback>? _notify;
  int _nextWatcher = 1;

  /// The async calls of a pipelined worker, made by [Smb2Pipeline.of] and
  /// closed by [disconnect], after the context.
  Smb2Pipeline? _pipeline;

  /// Frees the context of a client dropped without [disconnect]. No logoff
  /// is sent, so the server keeps the session until it times out.
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<smb2_context>)>>(
      smb2_destroy_context,
    ).cast(),
  );

  /// Closes the connection of a client dropped without [disconnect] once
  /// its context holds requests with Dart callbacks (a watch, a pipeline),
  /// which smb2_destroy_context() would call after their isolate is gone.
  /// The context's memory is lost; the server gets its files back at once.
  static final _closeFinalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<smb2_context>)>>(
      smb2_close_context,
    ).cast(),
  );

  /// Moves the client from [_finalizer] to [_closeFinalizer]: from here on
  /// its context holds requests whose callbacks are Dart code.
  void _holdDartCallbacks() {
    if (_holdsDartCallbacks) return;
    _holdsDartCallbacks = true;
    _finalizer.detach(this);
    _closeFinalizer.attach(this, _ctx.cast(), detach: this);
  }

  bool _holdsDartCallbacks = false;

  /// Creates a client that is not connected yet.
  Smb2Client();

  /// Whether the client is connected to a share.
  bool get isConnected => _ctx != nullptr;

  /// The largest read the server accepts in one request, negotiated at
  /// [connect]. Longer reads are split into several requests.
  int get maxReadSize {
    _ensureConnected();
    return smb2_get_max_read_size(_ctx);
  }

  /// The largest write the server accepts in one request, negotiated at
  /// [connect]. Longer writes are split into several requests.
  int get maxWriteSize {
    _ensureConnected();
    return smb2_get_max_write_size(_ctx);
  }

  /// Sets what a connection of [ctx] must have: encryption, signatures, a
  /// dialect.
  static void _protect(
    Pointer<smb2_context> ctx, {
    required bool seal,
    required bool signing,
    required Smb2Version version,
  }) {
    if (seal) smb2_set_seal(ctx, 1);
    if (signing) smb2_set_sign(ctx, 1);
    if (version != Smb2Version.any) {
      smb2_set_version(ctx, smb2_negotiate_version.fromValue(version.value));
    }
  }

  // ─── Share enumeration ───────────────────────────────────────────────────

  /// Lists the shares of [host], over a connection of its own to `IPC$`
  /// that it closes before returning. Needs no connected client. The
  /// credentials, [seal], [signing] and [version] work as in [connect].
  static List<Smb2ShareInfo> listShares({
    required String host,
    String? user,
    String? password,
    String? domain,
    Duration timeout = const Duration(seconds: 30),
    bool seal = false,
    bool signing = false,
    Smb2Version version = Smb2Version.any,
  }) {
    late List<Smb2ShareInfo> shares;
    listSharesInto(
      (found) => shares = found,
      host: host,
      user: user,
      password: password,
      domain: domain,
      timeout: timeout,
      seal: seal,
      signing: signing,
      version: version,
    );
    return shares;
  }

  // ─── Connection ─────────────────────────────────────────────────────────

  /// Connects to [share] on [host], disconnecting first if connected.
  ///
  /// Paths in later calls are relative to the share root; `''` is the root
  /// itself. [timeout] bounds every request, this one included; a request
  /// that runs out of it fails with [Smb2ErrorType.timeout]. A reply that is
  /// still arriving, on a slow link, is waited for beyond it.
  /// [connectTimeout], when given, bounds the connection instead (the TCP
  /// connect, the negotiation, the logon and the tree connect), so a host
  /// that does not answer is given up sooner than a slow request.
  ///
  /// With a null [password], or without a [user] and with an empty password,
  /// the logon is anonymous and the user name is not sent: that is how a share
  /// that allows guests is reached. For an account whose password is empty,
  /// pass `password: ''` with its [user]. A logon with a password that the
  /// server makes guest fails with [Smb2ErrorType.accessDenied].
  ///
  /// Throws [Smb2Exception] on failure.
  void connect({
    required String host,
    required String share,
    String? user,
    String? password,
    String? domain,
    Duration timeout = const Duration(seconds: 30),
    Duration? connectTimeout,
    bool seal = false,
    bool signing = false,
    Smb2Version version = Smb2Version.any,
  }) {
    if (isConnected) disconnect();
    final logon = _logonUser(user, password);
    final ctx = _newContext(
      user: logon,
      password: password,
      domain: domain,
      timeout: connectTimeout ?? timeout,
    );
    try {
      _protect(ctx, seal: seal, signing: signing, version: version);
      if (_lostSession != 0) smb2_set_previous_session_id(ctx, _lostSession);
      _connectContext(
        ctx,
        host: host,
        share: share,
        user: logon,
        signing: signing,
      );
      // A request takes its deadline when it is made: the ones from now on
      // get the timeout of the calls.
      if (connectTimeout != null) smb2_set_timeout(ctx, _seconds(timeout));
    } catch (_) {
      smb2_destroy_context(ctx);
      rethrow;
    }
    _ctx = ctx;
    _timeoutSeconds = _seconds(timeout);
    _finalizer.attach(this, ctx.cast(), detach: this);
  }

  /// Closes every open handle, logs off and frees the connection. Does
  /// nothing when not connected.
  void disconnect() => _disconnect(logoff: true);

  void _disconnect({required bool logoff}) {
    if (_ctx == nullptr) return;
    // Without a logoff nothing is sent: the context frees the handles.
    for (final w in _watchers.values.toList()) {
      logoff ? w.close() : w._fh = nullptr;
    }
    _watchers.clear();
    for (final h in _handles) {
      if (logoff) {
        final rc = smb2_close(_ctx, h._fh);
        // The line is dead: each close after it would wait its timeout.
        if (rc < 0 && _error(_ctx, 'Close failed', rc: rc).isNetworkFailure) {
          logoff = false;
        }
      }
      h._fh = nullptr;
    }
    _handles.clear();
    _finalizer.detach(this);
    _closeFinalizer.detach(this);
    _holdsDartCallbacks = false;
    if (logoff) smb2_disconnect_share(_ctx);
    // Calls the callbacks of requests still pending, a watch's included:
    // the notify callback must outlive it.
    smb2_destroy_context(_ctx);
    _ctx = nullptr;
    _notify?.close();
    _notify = null;
    _pipeline?._close();
    _pipeline = null;
  }

  /// Sends a keepalive echo. Returns when the server answers on the connection;
  /// throws [Smb2Exception] when it is lost. The echo goes outside the session,
  /// as Samba and the Linux client send it, so it checks the connection, not
  /// the logon.
  void echo() {
    _ensureConnected();
    _check(smb2_echo(_ctx), 'Echo failed');
  }

  // ─── Directories ────────────────────────────────────────────────────────

  /// Lists the entries of the directory at [path], without `.` and `..`.
  /// Each entry carries its metadata, so no request per entry is needed.
  List<Smb2DirEntry> listDirectory(String path) => _list(path).$3;

  /// The listing of [path], with the file ids of its `.` and `..` entries
  /// (0 when the server lists none).
  (int, int, List<Smb2DirEntry>) _list(String path) {
    _ensureConnected();
    final dir = using((arena) {
      final d = smb2_opendir(_ctx, _path(path, arena));
      if (d == nullptr) throw _error(_ctx, 'Cannot list directory', path: path);
      return d;
    });
    try {
      return _entries(_ctx, dir);
    } finally {
      smb2_closedir(_ctx, dir);
    }
  }

  /// Creates the directory [path].
  void mkdir(String path) {
    _ensureConnected();
    using((arena) {
      _check(smb2_mkdir(_ctx, _path(path, arena)), 'Mkdir failed', path: path);
    });
  }

  /// Removes the empty directory [path].
  void rmdir(String path) {
    _ensureConnected();
    using((arena) {
      _check(smb2_rmdir(_ctx, _path(path, arena)), 'Rmdir failed', path: path);
    });
  }

  // ─── Metadata ───────────────────────────────────────────────────────────

  /// The metadata of [path], in one compound request.
  Smb2Stat stat(String path) {
    _ensureConnected();
    return using((arena) {
      final out = arena<smb2_stat_64>();
      _check(
        smb2_stat(_ctx, _path(path, arena), out),
        'Stat failed',
        path: path,
      );
      return _stat(out.ref);
    });
  }

  /// The size of the file at [path], in bytes.
  int fileSize(String path) => stat(path).size;

  /// Whether [path] exists. Throws on any failure other than a missing
  /// path.
  bool exists(String path) {
    try {
      stat(path);
      return true;
    } on Smb2Exception catch (e) {
      if (e.isNotFound) return false;
      rethrow;
    }
  }

  /// Space statistics of the share that holds [path] (`''` for the root).
  Smb2StatVfs statvfs(String path) {
    _ensureConnected();
    return using((arena) {
      final out = arena<Smb2StatVfsNative>();
      _check(
        smb2_statvfs(_ctx, _path(path, arena), out),
        'Statvfs failed',
        path: path,
      );
      final s = out.ref;
      return Smb2StatVfs(
        blockSize: s.f_bsize,
        fragmentSize: s.f_frsize,
        totalBlocks: s.f_blocks,
        freeBlocks: s.f_bfree,
        availableBlocks: s.f_bavail,
        maxNameLength: s.f_namemax,
      );
    });
  }

  /// The target of the symbolic link at [path].
  String readlink(String path) {
    _ensureConnected();
    return using((arena) {
      // smb2_readlink copies with strncpy and reports no length: one zeroed
      // byte past the size it is given keeps the result terminated.
      final buf = arena<Uint8>(_readlinkBufferSize + 1);
      _check(
        smb2_readlink(
          _ctx,
          _path(path, arena),
          buf.cast(),
          _readlinkBufferSize,
        ),
        'Readlink failed',
        path: path,
      );
      return buf.cast<Utf8>().toDartString();
    });
  }

  /// Sets the last-modified and/or last-accessed time of [path].
  ///
  /// Fields left `null` are not changed. At least one must be given, after
  /// the Unix epoch (SMB reserves 0 for "leave unchanged"). Call it after
  /// the file's write handles are closed: the server refreshes the
  /// modified time on write and close.
  void setFileTimes(String path, {DateTime? modified, DateTime? accessed}) {
    _ensureConnected();
    if (modified == null && accessed == null) {
      throw _invalid('setFileTimes needs modified or accessed', path);
    }
    final mtime = modified?.microsecondsSinceEpoch ?? 0;
    final atime = accessed?.microsecondsSinceEpoch ?? 0;
    if ((modified != null && mtime <= 0) || (accessed != null && atime <= 0)) {
      throw _invalid('setFileTimes needs times after the Unix epoch', path);
    }
    using((arena) {
      _check(
        smb2_utimes(_ctx, _path(path, arena), atime, mtime),
        'Set file times failed',
        path: path,
      );
    });
  }

  // ─── Whole-file reads and writes ─────────────────────────────────────────

  /// Reads [length] bytes of [path] from [offset]: fewer only when the file
  /// ends first.
  Uint8List readFileRange(String path, {int offset = 0, required int length}) {
    _checkRange(offset, length, path);
    // One request (CREATE, READ, CLOSE) when one read carries it.
    if (readFileOnce(this, path, offset: offset, length: length)
        case (final address, final n, _)?) {
      return _nativeList(address, n);
    }
    // Else the open brings the first part, and no read goes past the size
    // it gave: one more would only learn that the file ends.
    final (address, n) = readOpenedNative(
      this,
      path,
      offset: offset,
      length: length,
      compound: !lastCompoundStoppedOnLink,
    );
    return _nativeList(address, n);
  }

  /// Reads the whole file at [path] into memory. For large files prefer
  /// [readFileChunked] or the pool's streaming helpers.
  Uint8List readFile(String path) {
    final (address, n) = readFileNative(this, path);
    return _nativeList(address, n);
  }

  /// The [n] bytes at [address], a buffer of the native heap, as a list
  /// that frees it once unreachable.
  static Uint8List _nativeList(int address, int n) {
    if (n == 0) return Uint8List(0);
    final bytes = Pointer<Uint8>.fromAddress(address);
    try {
      return Uint8List.fromList(bytes.asTypedList(n));
    } finally {
      malloc.free(bytes);
    }
  }

  /// Writes [data] to [path] with one request (CREATE, WRITE, CLOSE) when
  /// one write carries it, and returns whether it did.
  bool _writeOnce(
    String path,
    Uint8List data, {
    int offset = 0,
    bool truncate = false,
  }) {
    _ensureConnected();
    if (data.isEmpty) return false;
    final max = smb2_get_max_write_size(_ctx);
    if (max > 0 && data.length > max) return false;
    final buf = malloc<Uint8>(data.length);
    try {
      buf.asTypedList(data.length).setAll(0, data);
      return writeFileOnce(
        this,
        path,
        buf.address,
        data.length,
        offset: offset,
        truncate: truncate,
      );
    } finally {
      malloc.free(buf);
    }
  }

  /// Reads [path] in chunks of up to [chunkSize] bytes, keeping one handle
  /// open for the whole read and only one chunk in memory at a time.
  ///
  /// The handle is closed when the iteration reaches the end or throws. An
  /// iteration left earlier (a `break`, `take`, `first`) keeps it open
  /// until [disconnect]: read to the end, or use [openFileWithSize] and
  /// [readFromHandle] to close it yourself.
  ///
  /// A file that shrinks while it is read fails with [Smb2ErrorType.io],
  /// as [Smb2Pool.streamFile] does.
  Iterable<Uint8List> readFileChunked(
    String path, {
    int chunkSize = 1024 * 1024,
  }) sync* {
    if (chunkSize <= 0) throw _invalid('chunkSize must be positive', path);
    final (handle, size) = openFileWithSize(path);
    try {
      var offset = 0;
      while (offset < size) {
        final want = size - offset < chunkSize ? size - offset : chunkSize;
        final chunk = readFromHandle(handle, offset: offset, length: want);
        if (chunk.isEmpty) {
          throw Smb2Exception(
            'The file shrank while it was read: $offset of $size bytes',
            type: Smb2ErrorType.io,
            path: path,
          );
        }
        offset += chunk.length;
        yield chunk;
      }
    } finally {
      closeHandle(handle);
    }
  }

  /// Writes [data] to [path] at [offset], creating the file if it does not
  /// exist. The rest of the file is left as it is.
  void writeFileRange(String path, Uint8List data, {int offset = 0}) {
    _checkRange(offset, data.length, path);
    if (_writeOnce(path, data, offset: offset)) return;
    final handle = openFileWrite(path);
    _written(handle, () => writeToHandle(handle, data, offset: offset));
  }

  /// Replaces the content of [path] with [data], creating the file if it
  /// does not exist.
  void writeFile(String path, Uint8List data) {
    if (_writeOnce(path, data, truncate: true)) return;
    final handle = openFileWrite(path, truncate: true);
    _written(handle, () => writeToHandle(handle, data));
  }

  /// Replaces the content of [path] with [chunks], written in order through
  /// one handle, so only one chunk is in memory at a time.
  void writeFileChunked(String path, Iterable<Uint8List> chunks) {
    final handle = openFileWrite(path, truncate: true);
    _written(handle, () {
      var offset = 0;
      for (final chunk in chunks) {
        writeToHandle(handle, chunk, offset: offset);
        offset += chunk.length;
      }
    });
  }

  /// Runs [write] on [handle] and closes it. The close fails too when the
  /// server could not keep what was written.
  void _written(Smb2Handle handle, void Function() write) {
    try {
      write();
    } catch (_) {
      closeHandle(handle);
      rethrow;
    }
    closeWritten(this, handle);
  }

  /// Deletes the file [path]; a directory, or a link to one, fails with
  /// [Smb2ErrorType.isADirectory] (remove it with [rmdir]).
  void deleteFile(String path) {
    _ensureConnected();
    using((arena) {
      _check(
        smb2_unlink(_ctx, _path(path, arena)),
        'Delete failed',
        path: path,
      );
    });
  }

  /// Renames or moves [oldPath] to [newPath].
  ///
  /// When [newPath] exists the rename fails with
  /// [Smb2ErrorType.alreadyExists], unless [overwrite] is set: then a file
  /// at [newPath] is replaced in the same step, so there is never a moment
  /// without one. A directory at [newPath], or a file another client holds
  /// open, is not replaced even then ([Smb2ErrorType.accessDenied] or
  /// [Smb2ErrorType.inUse]).
  void rename(String oldPath, String newPath, {bool overwrite = false}) {
    _ensureConnected();
    using((arena) {
      _check(
        smb2_rename2(
          _ctx,
          _path(oldPath, arena),
          _path(newPath, arena),
          overwrite ? SMB2_RENAME_REPLACE_IF_EXISTS : 0,
        ),
        'Rename failed',
        path: oldPath,
      );
    });
  }

  /// Creates [newPath] as a hard link to the file [existingPath]: one file
  /// under two names, on the same share. Fails with
  /// [Smb2ErrorType.alreadyExists] when [newPath] exists, and on a server
  /// or file system without hard links with [Smb2ErrorType.notSupported].
  void link(String existingPath, String newPath) {
    _ensureConnected();
    using((arena) {
      _check(
        smb2_link(_ctx, _path(existingPath, arena), _path(newPath, arena)),
        'Link failed',
        path: newPath,
      );
    });
  }

  /// Creates a symbolic link at [linkPath] that points at [target].
  ///
  /// [target] is stored as given: a path relative to the link's directory,
  /// or, when it starts with a separator or a drive letter, an absolute
  /// path on the server. Set [directory] for a link to a directory, which
  /// Windows types apart from a link to a file.
  ///
  /// Windows servers allow it only to accounts that may create symbolic
  /// links (administrators by default); Samba stores the link only on a
  /// share that allows it. Elsewhere it fails with
  /// [Smb2ErrorType.accessDenied] or [Smb2ErrorType.notSupported].
  void symlink(String target, String linkPath, {bool directory = false}) {
    _ensureConnected();
    if (target.isEmpty || target.contains('\u0000')) {
      throw _invalid('The link target is empty or contains NUL', linkPath);
    }
    using((arena) {
      _check(
        smb2_symlink(
          _ctx,
          target.toNativeUtf8(allocator: arena).cast(),
          _path(linkPath, arena),
          directory ? SMB2_SYMLINK_DIRECTORY : 0,
        ),
        'Symlink failed',
        path: linkPath,
      );
    });
  }

  /// Truncates (or extends with zeros) the file [path] to [length] bytes.
  void truncate(String path, int length) {
    _ensureConnected();
    if (length < 0) throw _invalid('length must not be negative', path);
    using((arena) {
      _check(
        smb2_truncate(_ctx, _path(path, arena), length),
        'Truncate failed',
        path: path,
      );
    });
  }

  // ─── Handles ────────────────────────────────────────────────────────────

  /// Opens [path] for reading. Read it with [readFromHandle], then
  /// [closeHandle]: one open and one close for any number of reads.
  Smb2Handle openFile(String path) => _open(path, _flags.rdonly);

  /// Opens [path] for reading and returns its size with the handle.
  (Smb2Handle, int) openFileWithSize(String path) {
    final handle = openFile(path);
    try {
      return (handle, _openSize(handle));
    } catch (_) {
      closeHandle(handle);
      rethrow;
    }
  }

  /// Opens [path] for writing, creating it if it does not exist, and
  /// emptying it first when [truncate] is set. Write with [writeToHandle],
  /// then [closeHandle].
  Smb2Handle openFileWrite(String path, {bool truncate = false}) =>
      _open(path, _flags.wronly | _flags.creat | (truncate ? _flags.trunc : 0));

  /// Reads [length] bytes from [handle] at [offset]: fewer only when the
  /// file ends first.
  Uint8List readFromHandle(
    Smb2Handle handle, {
    int offset = 0,
    required int length,
  }) {
    final (address, n) = readNative(handle, offset: offset, length: length);
    return _nativeList(address, n);
  }

  /// Writes [data] to [handle] at [offset], split into requests the server
  /// accepts.
  void writeToHandle(Smb2Handle handle, Uint8List data, {int offset = 0}) {
    _checkRange(offset, data.length, handle.path);
    if (data.isEmpty) return;
    final buf = malloc<Uint8>(data.length);
    try {
      buf.asTypedList(data.length).setAll(0, data);
      writeNative(handle, buf.address, data.length, offset: offset);
    } finally {
      malloc.free(buf);
    }
  }

  /// Flushes the writes on [handle] to the server's disk.
  void fsyncHandle(Smb2Handle handle) {
    final fh = _live(handle);
    _check(smb2_fsync(_ctx, fh), 'Fsync failed', path: handle.path);
  }

  /// Truncates (or extends with zeros) the file of [handle] to [length]
  /// bytes.
  void ftruncateHandle(Smb2Handle handle, int length) {
    final fh = _live(handle);
    if (length < 0) throw _invalid('length must not be negative', handle.path);
    _check(
      smb2_ftruncate(_ctx, fh, length),
      'Ftruncate failed',
      path: handle.path,
    );
  }

  /// Closes [handle]. Closing a closed handle does nothing.
  void closeHandle(Smb2Handle handle) {
    if (handle.isClosed) return;
    _owned(handle);
    final fh = handle._fh;
    handle._fh = nullptr;
    _handles.remove(handle);
    if (_ctx != nullptr) smb2_close(_ctx, fh);
  }

  // ─── Change notification ─────────────────────────────────────────────────

  /// Watches the directory [path] for changes, and returns the
  /// [Smb2Watcher] that reports them: call [Smb2Watcher.next] to wait for
  /// the next ones, and [Smb2Watcher.close] when done.
  ///
  /// The server reports the changes in [filter] (a mask of
  /// [Smb2ChangeFilter] bits) to the entries of [path], and with
  /// [recursive] to everything below it. Changes are kept from the moment
  /// the watch starts, so none is lost between two calls of
  /// [Smb2Watcher.next]; when the server keeps more than it can report it
  /// sends a [Smb2ChangeAction.overflow] event instead.
  ///
  /// The other calls of the client go on while it watches, and collect the
  /// notifications that arrive meanwhile. The directory stays open, sharing
  /// delete: renamed, it stays watched, with its events under the old path;
  /// removed, [Smb2Watcher.next] fails with [Smb2ErrorType.notFound]. Once a
  /// client has watched, only [disconnect] frees its connection: neither the
  /// garbage collector nor the end of its isolate does, so call it before the
  /// isolate exits.
  ///
  /// Fails with [Smb2ErrorType.notADirectory] for a file, and with
  /// [Smb2ErrorType.notFound] for a path that does not exist.
  Smb2Watcher watch(
    String path, {
    bool recursive = false,
    int filter = Smb2ChangeFilter.defaults,
  }) {
    _ensureConnected();
    if (filter <= 0 || filter > Smb2ChangeFilter.all) {
      throw _invalid('filter must be a mask of Smb2ChangeFilter bits', path);
    }
    final fh = using(
      (arena) => smb2_open(_ctx, _path(path, arena), _flags.directory),
    );
    if (fh == nullptr) throw _error(_ctx, 'Watch failed', path: path);
    final watcher = Smb2Watcher._(
      this,
      _nextWatcher++,
      fh,
      path,
      recursive ? SMB2_CHANGE_NOTIFY_WATCH_TREE : 0,
      filter,
    );
    _notify ??= NativeCallable<_NotifyCallback>.isolateLocal(_onNotify)
      ..keepIsolateAlive = false;
    // From here on the context holds a request whose callback is Dart code.
    // smb2_destroy_context() would call it after the isolate exits, which
    // the VM aborts on: a client dropped without disconnect() only has its
    // connection closed.
    _holdDartCallbacks();
    _watchers[watcher._id] = watcher;
    try {
      _arm(watcher);
      // The server keeps the changes from when it has the request, which
      // may still be on its way: it has it once it answers an echo sent
      // after it.
      _check(smb2_echo(_ctx), 'Watch failed', path: path);
    } catch (_) {
      _watchers.remove(watcher._id);
      smb2_close(_ctx, fh);
      watcher._fh = nullptr;
      rethrow;
    }
    return watcher;
  }

  /// Sends a CHANGE_NOTIFY for [w]. The request waits on the server until
  /// something changes, so it is queued without libsmb2's timeout, which
  /// would otherwise end it; the other requests keep theirs.
  void _arm(Smb2Watcher w) {
    smb2_set_timeout(_ctx, 0);
    final int rc;
    try {
      rc = smb2_notify_change_filehandle_async(
        _ctx,
        w._fh,
        w._flags,
        w._filter,
        0,
        _notify!.nativeFunction,
        Pointer<Void>.fromAddress(w._id),
      );
    } finally {
      smb2_set_timeout(_ctx, _timeoutSeconds);
    }
    if (rc < 0) throw _error(_ctx, 'Watch failed', rc: rc, path: w.path);
  }

  /// libsmb2's callback for a CHANGE_NOTIFY reply. Runs inside
  /// smb2_service() or a sync call, on this isolate's thread. [status] is
  /// 0, a negative errno for a failed reply (its NT status is on [ctx]),
  /// or the informational NOTIFY_ENUM_DIR and NOTIFY_CLEANUP as they are.
  void _onNotify(
    Pointer<smb2_context> ctx,
    int status,
    Pointer<Void> data,
    Pointer<Void> id,
  ) {
    final list = data.cast<smb2_file_notify_change_information>();
    final w = _watchers[id.address];
    try {
      if (w == null || w.isClosed) return;
      if (status == _statusNotifyEnumDir) {
        w._events.add(Smb2ChangeEvent(Smb2ChangeAction.overflow, w._base));
      } else if (status != 0 || list == nullptr) {
        w._failure = _notifyError(ctx, status, w.path);
        return;
      } else {
        for (var p = list; p != nullptr; p = p.ref.next) {
          final name = p.ref.name;
          w._events.add(
            name == nullptr
                // An empty reply: the server dropped what it had.
                ? Smb2ChangeEvent(Smb2ChangeAction.overflow, w._base)
                : Smb2ChangeEvent(
                    Smb2ChangeAction.fromValue(p.ref.action),
                    changePath(w._base, _string(name)),
                  ),
          );
        }
      }
      try {
        _arm(w);
      } on Smb2Exception catch (e) {
        w._failure = e;
      }
    } finally {
      if (list != nullptr) free_smb2_file_notify_change_information(ctx, list);
    }
  }

  // ─── Native buffers (for the pool's workers) ──────────────────────────────

  /// Reads up to [length] bytes of [handle] at [offset] into a buffer from
  /// `malloc`, and returns its address and the bytes read. The caller owns
  /// the buffer (null when nothing was read) and frees it with `malloc`.
  ///
  /// The pool's workers send the address to the main isolate, which wraps
  /// it without copying.
  @internal
  (int, int) readNative(
    Smb2Handle handle, {
    int offset = 0,
    required int length,
  }) {
    _live(handle);
    _checkRange(offset, length, handle.path);
    if (length == 0) return (0, 0);
    final buf = allocateBytes(length, 'the read', handle.path);
    try {
      final n = readNativeInto(
        this,
        handle,
        buf.address,
        offset: offset,
        length: length,
      );
      if (n > 0) return (buf.address, n);
    } catch (_) {
      malloc.free(buf);
      rethrow;
    }
    malloc.free(buf);
    return (0, 0);
  }

  /// Writes [length] bytes from the native buffer at [address] to [handle]
  /// at [offset]. The buffer stays the caller's. Fails with
  /// [Smb2ErrorType.cancelled] before the first request that [stop] says not
  /// to send.
  @internal
  void writeNative(
    Smb2Handle handle,
    int address,
    int length, {
    int offset = 0,
    bool Function()? stop,
  }) {
    final fh = _live(handle);
    _checkRange(offset, length, handle.path);
    final buf = Pointer<Uint8>.fromAddress(address);
    final max = smb2_get_max_write_size(_ctx);
    final chunk = max > 0 ? max : _writeChunkFallback;
    var done = 0;
    while (done < length) {
      if (stop != null && stop()) {
        throw Smb2Exception(
          'Cancelled after $done of $length bytes',
          type: Smb2ErrorType.cancelled,
          path: handle.path,
        );
      }
      final want = length - done < chunk ? length - done : chunk;
      final n = smb2_pwrite(_ctx, fh, buf + done, want, offset + done);
      if (n < 0) throw _error(_ctx, 'Write failed', rc: n, path: handle.path);
      if (n == 0) {
        throw Smb2Exception(
          'Write made no progress at ${offset + done}',
          type: Smb2ErrorType.io,
          path: handle.path,
        );
      }
      if (n > want) throw _overrun('Write', n, want, handle.path);
      done += n;
    }
  }

  // ─── Helpers ────────────────────────────────────────────────────────────

  void _ensureConnected() {
    if (_ctx == nullptr) {
      throw const Smb2Exception(
        'Not connected: call connect() first',
        type: Smb2ErrorType.state,
      );
    }
  }

  Smb2Handle _open(String path, int flags, {bool shareDelete = false}) {
    _ensureConnected();
    final fh = using((arena) {
      final name = _path(path, arena);
      return shareDelete
          ? smb2_open2(_ctx, name, flags, SMB2_OPEN_SHARE_DELETE)
          : smb2_open(_ctx, name, flags);
    });
    if (fh == nullptr) throw _error(_ctx, 'Open failed', path: path);
    final handle = Smb2Handle._(this, fh, path);
    _handles.add(handle);
    return handle;
  }

  /// The size of the file at the moment [handle] was opened, which the
  /// reply to the CREATE carries: libsmb2 keeps it, and smb2_lseek to the
  /// end reads it back with no request to the server. The handle's own
  /// offset moves, which no call of this client reads: they all pass one.
  int _openSize(Smb2Handle handle) {
    final fh = _live(handle);
    final size = smb2_lseek(_ctx, fh, 0, _seekEnd, nullptr);
    if (size < 0) {
      throw _error(_ctx, 'Seek failed', rc: size, path: handle.path);
    }
    return size;
  }

  /// The native handle of an open [handle] of this client.
  Pointer<smb2fh> _live(Smb2Handle handle) {
    _owned(handle);
    if (handle.isClosed) {
      throw Smb2Exception(
        'The handle is closed',
        type: Smb2ErrorType.state,
        path: handle.path,
      );
    }
    _ensureConnected();
    return handle._fh;
  }

  void _owned(Smb2Handle handle) {
    if (!identical(handle._client, this)) {
      throw Smb2Exception(
        'The handle belongs to another client',
        type: Smb2ErrorType.state,
        path: handle.path,
      );
    }
  }

  void _check(int rc, String what, {String? path}) {
    if (rc < 0) throw _error(_ctx, what, rc: rc, path: path);
  }
}

/// The entries of [dir], an open listing on [ctx], with the file ids of
/// its `.` and `..` entries (0 when the server lists none). Reads what
/// libsmb2 holds already: no request goes out.
(int, int, List<Smb2DirEntry>) _entries(
  Pointer<smb2_context> ctx,
  Pointer<smb2dir> dir,
) {
  final results = <Smb2DirEntry>[];
  var self = 0, up = 0;
  for (
    var ent = smb2_readdir(ctx, dir);
    ent != nullptr;
    ent = smb2_readdir(ctx, dir)
  ) {
    // The entry is recycled by the next readdir: copy it now.
    final name = _string(ent.ref.name);
    if (name == '.') {
      self = ent.ref.st.smb2_ino;
    } else if (name == '..') {
      up = ent.ref.st.smb2_ino;
    } else {
      results.add(Smb2DirEntry(name: name, stat: _stat(ent.ref.st)));
    }
  }
  return (self, up, results);
}

/// Opens [path] on [client] for writing, as [Smb2Client.openFileWrite]
/// does, but lets others delete or rename the file while it is open
/// (FILE_SHARE_DELETE).
///
/// For the temporary files the pool writes and renames into place. When
/// the connection dies under one, the server keeps the dead session's
/// handle until it notices, which with a server that hangs may be never;
/// opened this way, that handle does not refuse the rename, or the delete
/// that cleans up, over the new connection. A file of the user's is never
/// opened so: nobody should rename it away under a handle.
@internal
Smb2Handle openTemporaryWrite(
  Smb2Client client,
  String path, {
  bool truncate = false,
}) => client._open(
  path,
  _flags.wronly | _flags.creat | (truncate ? _flags.trunc : 0),
  shareDelete: true,
);

/// Opens [path] on [client] for reading, and lets others delete or rename
/// the file while it is open.
@internal
Smb2Handle openShared(Smb2Client client, String path) =>
    client._open(path, _flags.rdonly, shareDelete: true);

/// Opens [path] on [client] for writing after the connection it was open on
/// was lost: neither emptied nor made again. A file that is gone was removed
/// or renamed by someone else meanwhile, and a new one in its place would
/// hold only what is written from now on.
@internal
Smb2Handle openWriteAgain(
  Smb2Client client,
  String path, {
  required bool temporary,
}) => client._open(path, _flags.wronly, shareDelete: temporary);

/// The listing of [path] by [client], with the file ids of its `.` and
/// `..` entries, 0 when the server lists none. Samba gives `..` the id of
/// the real parent, so a directory whose `..` is not the directory it was
/// listed in is a link the server follows.
@internal
(int, int, List<Smb2DirEntry>) listDirectoryIds(
  Smb2Client client,
  String path,
) => client._list(path);

/// Longest symlink target read; Linux's PATH_MAX.
const int _readlinkBufferSize = 4096;

/// Read size when the server reports no MaxReadSize.
const int _readChunkFallback = 1024 * 1024;

/// The whence of smb2_lseek that seeks from the end: SEEK_END, 2 on every
/// platform libsmb2 is built for.
const int _seekEnd = 2;

/// Write size when the server reports no MaxWriteSize.
const int _writeChunkFallback = 1024 * 1024;

/// [Smb2Client.listShares], which gives the shares to [onShares] as soon as
/// they are here and closes the connection after that.
@internal
void listSharesInto(
  void Function(List<Smb2ShareInfo> shares) onShares, {
  required String host,
  required String? user,
  required String? password,
  required String? domain,
  required Duration timeout,
  required bool seal,
  required bool signing,
  required Smb2Version version,
}) {
  final logon = _logonUser(user, password);
  final ctx = _newContext(
    user: logon,
    password: password,
    domain: domain,
    timeout: timeout,
  );
  try {
    Smb2Client._protect(ctx, seal: seal, signing: signing, version: version);
    _connectContext(
      ctx,
      host: host,
      share: r'IPC$',
      user: logon,
      signing: signing,
    );
    try {
      final reply = smb2_share_enum_sync(
        ctx,
        smb2_share_info_level.SMB2_SHARE_INFO_1,
      );
      if (reply == nullptr) {
        throw _error(ctx, 'Share enumeration failed');
      }
      try {
        final count = reply.ref.entries_read;
        final infos = reply.ref.share_info.info_1;
        onShares([
          if (infos != nullptr)
            for (var i = 0; i < count; i++)
              Smb2ShareInfo(
                name: _string(infos[i].netname),
                type: infos[i].type,
                remark: _string(infos[i].remark),
              ),
        ]);
      } finally {
        smb2_free_data(ctx, reply.cast());
      }
    } finally {
      smb2_disconnect_share(ctx);
    }
  } finally {
    smb2_destroy_context(ctx);
  }
}
