// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The worker isolate: owns one [Smb2Client] and serves the [Call]s of
/// its [Worker] proxy in order — or, pipelined, keeps its reads and stats
/// in flight together (pipeline.dart).
///
/// @docImport 'worker.dart';
library;

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io' show sleep;
import 'dart:isolate';
import 'dart:math';

import 'package:ffi/ffi.dart';

import '../ffi/allocate.dart';
import '../ffi/wake.dart';
import '../smb2_client.dart';
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import 'protocol.dart';
import 'window.dart';

part 'pipeline.dart';
part 'worker_faults.dart';

/// Entry point of a worker isolate. Connects, then answers [Ready] — or a
/// [Failure] with id -1 when the connection (or loading libsmb2) fails.
void workerMain(Init init) {
  final replies = init.replies;
  if (init.exitBeforeConnect) Isolate.exit();
  if (init.neverReady) {
    ReceivePort(); // Keeps the isolate alive, silent.
    return;
  }
  final Smb2Client client;
  try {
    final p = init.params;
    client = Smb2Client();
    replaceSession(client, init.previousSession);
    client.connect(
      host: p.host,
      share: p.share,
      user: p.user,
      password: p.password,
      domain: p.domain,
      timeout: p.timeout,
      connectTimeout: p.connectTimeout,
      seal: p.seal,
      signing: p.signing,
      version: p.version,
    );
  } on Smb2Exception catch (e) {
    replies.send(Failure(-1, e));
    return;
  } catch (e) {
    // libsmb2 could not be loaded, or anything else unexpected.
    replies.send(
      Failure(-1, Smb2Exception('Cannot start the worker: $e', cause: e)),
    );
    return;
  }

  final commands = ReceivePort();
  final server = _Server(client, replies, commands);
  server.interruptFd = init.interruptFd;
  server.cancelFd = init.cancelFd;
  if (init.wakeFd case final wakeFd?) {
    final pipeline = Smb2Pipeline.of(client);
    final fixed = init.readWindow;
    final board = fixed == null ? LinkBoard(init.board) : null;
    LaneWindow window(int max, {required bool write}) => board == null
        ? LaneWindow.fixed(fixed!, init.subRead, maxSize: max, write: write)
        : LaneWindow(
            board,
            init.line,
            write: write,
            maxPart: init.subRead,
            maxSize: max,
          );
    final async = server.async = _Async(
      server,
      pipeline,
      wakeFd,
      read: window(pipeline.maxReadSize, write: false),
      write: window(pipeline.maxWriteSize, write: true),
    );
    if (board != null) async.seed();
  }
  replies.send(Ready(commands.sendPort, sessionOf(client)));
  commands.listen((Object? message) => server.handle(message! as Call));
}

/// How long a sync worker waits for the close of a handle nobody waits for
/// (one garbage collected, or opened by a cancelled call), and then for the
/// echo that tells whether the line is dead.
const _unawaitedCloseSeconds = 5;

final class _Server {
  final Smb2Client client;
  final SendPort replies;
  final ReceivePort commands;
  final Map<int, Smb2Handle> handles = {};
  int nextHandle = 1;

  /// The faults the tests ask for, with the [Injection] requests.
  late final _Faults faults = _Faults(this);

  /// The async side of a pipelined worker; null when it serves every call
  /// in turn.
  _Async? async;

  _Server(this.client, this.replies, this.commands);

  /// What interrupts a call of this sync worker ([Init.interruptFd]);
  /// null for a pipelined one.
  int? interruptFd;

  /// Where the pool writes the ids of the calls it cancels
  /// ([Init.cancelFd]), and those read from it of calls not served yet.
  int? cancelFd;
  final Set<int> _cancelled = {};

  /// The calls skipped, cancelled before they started.
  int skipped = 0;

  /// Whether [c] was cancelled before it started: the calls come in the
  /// order of their ids, so the ids up to its own are dropped once read.
  bool _cancelledBefore(Call c) {
    final fd = cancelFd;
    if (fd == null || c.id == 0) return false;
    _cancelled.addAll(WakeChannel.readTokens(fd));
    if (_cancelled.isEmpty) return false;
    final hit = _cancelled.contains(c.id);
    _cancelled.removeWhere((id) => id <= c.id);
    return hit;
  }

  /// The call being served.
  int _serving = 0;

  /// Whether the call being served was cancelled meanwhile.
  bool _cancelledMeanwhile() {
    final fd = cancelFd;
    if (fd == null || _serving == 0) return false;
    _cancelled.addAll(WakeChannel.readTokens(fd));
    return _cancelled.contains(_serving);
  }

  /// The calls a cancellation interrupts, freeing the worker at once (see
  /// [abortable]). Not the writes of whole files, which stop between two
  /// requests: the server may still carry out one on its way, over what a
  /// later call writes, so the pool has to know when it is done.
  static bool _interruptible(Request<Object?> r) =>
      abortable(r) && r is! WriteFile && r is! WriteRange;

  void handle(Call c) {
    final r = c.request;
    if (faults.intercept(c)) return;
    if (lineLost case final e? when _refusedOnceLost(r)) {
      _fail(c, e);
      return;
    }
    if (r is! Injection && r is! Close && _cancelledBefore(c)) {
      // Its caller has a cancelled error already: nothing to send but the
      // reply that frees what the request holds.
      skipped++;
      _fail(
        c,
        const Smb2Exception(
          'Cancelled before it started',
          type: Smb2ErrorType.cancelled,
        ),
      );
      return;
    }
    final async = this.async;
    _serving = c.id;
    try {
      if (async == null && c.id == 0 && r is CloseHandle) {
        final h = handles.remove(r.id);
        if (h != null) closeUnawaited(client, h, _unawaitedCloseSeconds);
      } else if (async == null || !async.serve(c)) {
        final fd = interruptFd;
        final value = fd != null && c.id != 0 && _interruptible(r)
            ? interruptible(client, fd, c.id, () => _run(r, c.buffer))
            : _run(r, c.buffer);
        if (faults.loseReply(r)) {
          throw const Smb2Exception(
            'Injected loss of the reply',
            type: Smb2ErrorType.connection,
          );
        }
        _reply(c, value);
      }
    } on Smb2Exception catch (e) {
      _fail(c, e);
    } catch (e) {
      _fail(c, Smb2Exception('Unexpected worker error: $e', cause: e));
    }
    // A sync call served the async requests too: send what they freed. Not
    // in a finally: an isolate being killed unwinds through it, and settle
    // calls into libsmb2, whose callbacks the VM refuses to run then.
    async?.settle();
    _tellClosed();
    if (r is Close) commands.close();
  }

  void _reply(Call c, Object? value) {
    if (c.id != 0) {
      replies.send(Reply(c.id, value, closing: _closing.containsKey(c.id)));
    }
  }

  /// The directories listed that the server is still closing, by the id of
  /// the listing.
  final Map<int, ClosingDir> _closing = {};

  /// Whether a directory listed is still open on the server.
  bool get closing => _closing.isNotEmpty;

  /// Keeps the directory that the listing [id] left open.
  void Function(ClosingDir dir) _keepDir(int id) =>
      (dir) => _closing[id] = dir;

  /// How often a sync worker with nothing to do looks for the reply to the
  /// close of a directory.
  static const _closingPoll = Duration(milliseconds: 5);
  Timer? _closingTimer;

  /// Tells the pool of the directories closed since. A sync worker reads the
  /// replies while it serves other calls, or, with none, between two looks
  /// at the socket: it never waits for one, as a call may come.
  void _tellClosed() {
    if (_closing.isEmpty) return;
    _closing.removeWhere((id, dir) {
      if (dir.isClosing) return false;
      dir.free();
      replies.send(DirClosed(id));
      return true;
    });
    if (_closing.isEmpty || async != null) return;
    _closingTimer ??= Timer(_closingPoll, () {
      _closingTimer = null;
      serveArrived(client);
      _tellClosed();
    });
  }

  /// The network failure of a call. The pool replaces the worker for it
  /// and repeats the call, so those queued behind are refused, not run: one
  /// that the old line still answered, as after a call that only timed out,
  /// would be undone by the repeat of the call before it.
  Smb2Exception? lineLost;

  /// Whether [r] is refused once the line is lost. A pipelined worker
  /// answers the closes itself, as when the connection breaks.
  bool _refusedOnceLost(Request<Object?> r) => switch (r) {
    Injection() || Close() || AbortCall() => false,
    CloseHandle() => async == null,
    _ => true,
  };

  void _fail(Call c, Smb2Exception e) {
    if (e.isNetworkFailure) lineLost ??= e;
    if (c.id != 0) replies.send(Failure(c.id, e));
  }

  Smb2Handle _handle(int id, String what) {
    final h = handles[id];
    if (h == null) {
      throw Smb2Exception('$what: unknown handle', type: Smb2ErrorType.state);
    }
    return h;
  }

  int _keep(Smb2Handle h) {
    final id = nextHandle++;
    handles[id] = h;
    return id;
  }

  /// Serves [r], with the native [buffer] of a write, which stays the main
  /// isolate's: it frees it on the reply. Sends each family of requests to
  /// its own handler.
  Object? _run(Request<Object?> r, int? buffer) => switch (r) {
    ListDirectory() ||
    ListDirectoryIds() ||
    Stat() ||
    StatVfs() ||
    Readlink() ||
    Mkdir() ||
    Rmdir() ||
    DeleteFile() ||
    Rename() ||
    Link() ||
    Symlink() ||
    Truncate() ||
    SetFileTimes() => _paths(r),
    final Batch b =>
      faults.refuses(b)
          ? _none(b)
          : _batchCall(b).run(client, window: b.paths.length),
    Open() ||
    OpenWithSize() ||
    OpenRead() ||
    OpenWrite() ||
    ReadHandle() ||
    ReadHandleInto() ||
    WriteHandle() ||
    FsyncHandle() ||
    FtruncateHandle() ||
    CloseHandle() => _handles(r, buffer),
    ReadFile() ||
    ReadRange() ||
    WriteFile() ||
    CreateFile() ||
    WriteRange() => _files(r, buffer),
    OpenCopy() || CopyChunks() => _copy(r),
    Echo() || Probe() || Close() || AbortCall() => _control(r),
    final Injection i => faults.serve(i),
  };

  static BatchCall _batchCall(Batch b) => switch (b.kind) {
    BatchKind.delete => BatchCall.delete(b.paths),
    BatchKind.rmdir => BatchCall.rmdir(b.paths),
    BatchKind.mkdir => BatchCall.mkdir(b.paths),
    BatchKind.copy => BatchCall.copy(
      b.paths,
      b.parts,
      b.targets,
      overwrite: b.overwrite,
    ),
  };

  /// The answer to [b] when none of it was done.
  static List<int> _none(Batch b) => [
    for (var i = 0; i < b.paths.length; i++) i,
  ];

  /// The calls on a path: the metadata, and the changes made without a
  /// handle.
  Object? _paths(Request<Object?> r) {
    switch (r) {
      case ListDirectory(:final path):
        return listKeeping(client, path, _keepDir(_serving)).$3;
      case ListDirectoryIds(:final path):
        return listKeeping(client, path, _keepDir(_serving));
      case Stat(:final path):
        return client.stat(path);
      case StatVfs(:final path):
        return client.statvfs(path);
      case Readlink(:final path):
        return client.readlink(path);
      case Mkdir(:final path):
        client.mkdir(path);
      case Rmdir(:final path):
        client.rmdir(path);
      case DeleteFile(:final path):
        client.deleteFile(path);
      case Rename(:final oldPath, :final newPath, :final overwrite):
        client.rename(oldPath, newPath, overwrite: overwrite);
      case Link(:final existingPath, :final newPath):
        client.link(existingPath, newPath);
      case Symlink(:final target, :final linkPath, :final directory):
        client.symlink(target, linkPath, directory: directory);
      case Truncate(:final path, :final length):
        client.truncate(path, length);
      case SetFileTimes(:final path, :final modifiedUs, :final accessedUs):
        client.setFileTimes(
          path,
          modified: _time(modifiedUs),
          accessed: _time(accessedUs),
        );
      default:
        throw _misrouted(r);
    }
    return null;
  }

  /// The calls on a handle the worker keeps.
  Object? _handles(Request<Object?> r, int? buffer) {
    switch (r) {
      case Open(:final path):
        return _keep(client.openFile(path));
      case OpenWithSize(:final path):
        final (h, size) = client.openFileWithSize(path);
        return (_keep(h), size);
      case OpenRead(:final path, :final offset, :final length):
        final (h, address, n, size) = openReadNative(
          client,
          path,
          offset: offset,
          length: length,
        );
        // A short read cuts the bytes the open brought, as it does those of
        // a handle read asked for as far as the file goes.
        return (_keep(h), NativeBytes(address, faults.readLength(n)), size);
      case OpenWrite(
        :final path,
        :final truncate,
        :final temporary,
        :final create,
      ):
        return _keep(
          create
              ? temporary
                    ? openTemporaryWrite(client, path, truncate: truncate)
                    : client.openFileWrite(path, truncate: truncate)
              : openWriteAgain(client, path, temporary: temporary),
        );
      case ReadHandle(:final id, :final offset, :final length):
        final h = _handle(id, 'Read');
        if (faults.emptyRead()) return const NativeBytes(0, 0);
        return _bytes(
          client.readNative(
            h,
            offset: offset,
            length: faults.readLength(length),
          ),
        );
      case ReadHandleInto(:final id, :final offset, :final length):
        final h = _handle(id, 'Read');
        if (faults.emptyRead()) return 0;
        return readNativeInto(
          client,
          h,
          buffer!,
          offset: offset,
          length: faults.readLength(length),
        );
      case WriteHandle(:final id, :final length, :final offset):
        client.writeNative(
          _handle(id, 'Write'),
          buffer!,
          length,
          offset: offset,
        );
      case FsyncHandle(:final id):
        client.fsyncHandle(_handle(id, 'Fsync'));
      case FtruncateHandle(:final id, :final length):
        client.ftruncateHandle(_handle(id, 'Ftruncate'), length);
      case CloseHandle(:final id):
        final h = handles.remove(id);
        if (h != null) client.closeHandle(h);
      default:
        throw _misrouted(r);
    }
    return null;
  }

  /// The whole-file calls: one request when one carries the file, else an
  /// open, the transfer and a close.
  Object? _files(Request<Object?> r, int? buffer) {
    switch (r) {
      case ReadFile(:final path):
        return _bytes(readFileNative(client, path));
      case ReadRange(:final path, :final offset, :final length):
        return _readRange(path, offset, length);
      case WriteFile(:final path, :final length):
        _write(path, buffer!, length, truncate: true);
      case CreateFile(:final path, :final length):
        return createFileOnce(client, path, buffer!, length);
      case WriteRange(:final path, :final length, :final offset):
        _write(path, buffer!, length, offset: offset);
      default:
        throw _misrouted(r);
    }
    return null;
  }

  NativeBytes _readRange(String path, int offset, int length) {
    // One request when one read carries it; a negative length is left to
    // readNative, which rejects it.
    if (length < 0) {
      // readNative rejects it, as it rejects a negative offset.
      final (h, _) = client.openFileWithSize(path);
      try {
        return _bytes(client.readNative(h, offset: offset, length: length));
      } finally {
        client.closeHandle(h);
      }
    }
    if (length > 0) {
      final once = readFileOnce(client, path, offset: offset, length: length);
      if (once != null) return NativeBytes(once.$1, once.$2);
    }
    // The open brings the first part, and no read goes past the size it
    // gave: one more would only learn that the file ends.
    return _bytes(
      readOpenedNative(
        client,
        path,
        offset: offset,
        length: length,
        compound: !lastCompoundStoppedOnLink,
      ),
    );
  }

  /// A [WriteFile] (with [truncate]) or a [WriteRange] (at [offset]),
  /// stopped before its next request when its caller gives up.
  void _write(
    String path,
    int buffer,
    int length, {
    bool truncate = false,
    int offset = 0,
  }) {
    final once = writeFileOnce(
      client,
      path,
      buffer,
      length,
      offset: offset,
      truncate: truncate,
    );
    if (once) return;
    final h = client.openFileWrite(path, truncate: truncate);
    try {
      client.writeNative(
        h,
        buffer,
        length,
        offset: offset,
        stop: _cancelledMeanwhile,
      );
    } finally {
      client.closeHandle(h);
    }
  }

  /// The server-side copy: the two handles, then the chunks.
  Object? _copy(Request<Object?> r) {
    switch (r) {
      case OpenCopy(:final source, :final target):
        final (from, size) = client.openFileWithSize(source);
        final Smb2Handle to;
        try {
          to = openTemporaryWrite(client, target, truncate: true);
        } catch (_) {
          client.closeHandle(from);
          rethrow;
        }
        return (_keep(from), _keep(to), size);
      case CopyChunks(
        :final source,
        :final target,
        :final offset,
        :final length,
      ):
        faults.checkCopy();
        return copyChunks(
          client,
          _handle(source, 'Copy'),
          _handle(target, 'Copy'),
          offset: offset,
          length: length,
        );
      default:
        throw _misrouted(r);
    }
  }

  /// The connection itself.
  Object? _control(Request<Object?> r) {
    switch (r) {
      case Echo():
        client.echo();
      case Probe(:final seconds):
        echoWithin(client, seconds);
      case Close(logoff: true):
        // A handle must not close under a read in flight.
        async?.drain();
        handles.clear();
        client.disconnect();
      case Close():
        handles.clear();
        dropConnection(client);
      case AbortCall():
        // Only a pipelined worker holds calls it has not sent.
        break;
      default:
        throw _misrouted(r);
    }
    return null;
  }
}

/// A request [_Server._run] sent to the wrong family's handler: a bug.
StateError _misrouted(Request<Object?> r) =>
    StateError('${r.runtimeType} sent to the wrong handler');

DateTime? _time(int? us) =>
    us == null ? null : DateTime.fromMicrosecondsSinceEpoch(us, isUtc: true);

NativeBytes _bytes((int, int) read) => NativeBytes(read.$1, read.$2);
