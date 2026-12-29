// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Files opened through a [Smb2Pool].
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../smb2_cancel_token.dart';
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import 'file_identity.dart';
import 'pool.dart';
import 'protocol.dart';
import 'worker.dart';

/// A worker slot of a pool: the worker serving it now, and what is under way
/// to replace it.
@internal
final class Slot {
  /// The worker serving the slot now.
  Worker worker;

  /// Whether a worker has ever connected for the slot: the pool is made with
  /// one that has, and works without the others.
  bool joined = false;

  /// Whether the slot has tried to connect.
  bool tried = false;

  /// Whether the first connection of the slot is being made.
  bool joining = false;

  /// Why the server would not take one more connection, for a slot that never
  /// [joined] while others did: it is tried again now and then, and the
  /// others are not held back by it.
  Smb2Exception? leftOut;

  /// The replacement being connected, while there is one: completes with
  /// the [Worker], or with the error it failed with as a value.
  Future<Object>? reconnecting;

  /// The background retry after a failed reconnect, while one is due.
  Timer? retry;

  /// Reconnects that failed in a row, for the retry's backoff.
  int failures = 0;

  /// The [Probe] on its way to [worker], with the reconnect it may lead
  /// to, while there is one.
  Future<void>? probe;

  /// Calls that wait for [probe], not sent yet.
  int held = 0;

  /// The handles of the slot not closed yet.
  int files = 0;

  /// What a new call would find before it: the requests of [worker] and
  /// the calls held.
  int get load => worker.load + held;

  /// The echo of [probe] alone, with the error it failed with or null.
  Future<Object?>? echo;

  /// The worker a [Probe] found dead, with why its reconnect then failed:
  /// a call that waited for that probe fails with it instead of trying the
  /// same reconnect again at once.
  (Worker, Smb2Exception)? lost;

  /// Why the reconnect of [worker] that a probe started failed, while
  /// [worker] is still that dead one; null otherwise.
  Smb2Exception? get lostOnProbe => switch (lost) {
    (final dead, final why) when identical(dead, worker) && !dead.isUsable =>
      why,
    _ => null,
  };

  /// Whether the slot is one of the pool's interactive workers, which
  /// serve [Interactive] requests only.
  final bool interactive;

  /// A slot whose worker is still to connect.
  Slot({this.interactive = false}) : worker = Worker.absent();
}

/// A file opened through a [Smb2Pool], bound to one of its workers.
///
/// Read it with [read], write it with [write] and close it with [close],
/// or pass it to the pool's handle methods ([Smb2Pool.readFromHandle],
/// [Smb2Pool.writeToHandle], [Smb2Pool.closeHandle], ...), which these
/// are; or let [Smb2Pool.withFile] and the streaming helpers manage it.
///
/// When the worker's connection drops, the pool reconnects it and opens
/// the file again before the next call on the handle, so a handle outlives
/// a reconnect; one that reads goes to another worker when its own cannot.
/// When another file is at its path by then, the calls on it fail with
/// [Smb2ErrorType.io] rather than go on in that one. Once closed it stays
/// closed: closing it again does nothing, and any other use throws a
/// [Smb2Exception] of type [Smb2ErrorType.state]. A handle dropped without
/// being closed is closed when it is garbage collected.
///
/// {@category Reading and writing}
final class Smb2PoolHandle {
  /// The share-relative path the handle was opened for.
  final String path;

  /// Whether the handle writes (it was opened with
  /// [Smb2Pool.openFileWrite]).
  final bool writable;

  /// The size of the file when the handle was opened for reading, which
  /// the reply to the open carries: knowing it takes no request of its
  /// own. Null for a handle opened for writing.
  final int? size;

  final Smb2Pool _pool;

  /// Whether the file is a temporary one of the pool's, opened so that it
  /// can be renamed or removed while a handle is open.
  final bool _temporary;

  /// Whether others may delete or rename the file while a handle that
  /// reads is open.
  final bool _shareDelete;

  Slot _slot;

  /// The worker that has the file open, as [_id].
  Worker _worker;
  int _id;
  FileIdentity _identity;
  bool _closed = false;

  /// Where the file is, for the finalizer.
  final _Leak _leak;

  /// The file being opened again: completes with null, or with the error it
  /// failed with as a value, for the callers of any zone.
  Future<Object?>? _reopening;

  /// The calls started before a close and not sent yet (see
  /// [Smb2PoolHandleInternal.started]).
  final Set<Completer<void>> _started = {};

  /// The calls made and not sent yet, by number, oldest first.
  final Set<int> _unsent = {};

  /// The calls sent and not done yet, oldest first, by the worker each went
  /// to. One sent to a worker replaced since may come back, to be repeated.
  final Map<Worker, Set<int>> _sent = {};

  /// The calls that wait for those before them (see
  /// [Smb2PoolHandleInternal.turn]).
  final Map<int, Completer<void>> _turns = {};
  int _nextCall = 0;

  Smb2PoolHandle._(
    this._pool,
    this._slot,
    Opened file,
    this.path, {
    required this.writable,
    bool temporary = false,
    bool shareDelete = false,
  }) : _temporary = temporary,
       _shareDelete = shareDelete,
       size = writable ? null : file.size,
       _id = file.id,
       _identity = file.identity,
       _worker = _slot.worker,
       _leak = _Leak(_slot, _slot.worker, file.id) {
    _slot.files++;
    _finalizer.attach(this, _leak, detach: this);
  }

  /// Whether [Smb2Pool.closeHandle] was called on the handle.
  bool get isClosed => _closed;

  /// Reads [length] bytes at [offset]: fewer only when the file ends
  /// first. Same as [Smb2Pool.readFromHandle].
  Future<Uint8List> read({
    int offset = 0,
    required int length,
    Smb2CancelToken? cancelToken,
  }) => _pool.readFromHandle(
    this,
    offset: offset,
    length: length,
    cancelToken: cancelToken,
  );

  /// Writes [data] at [offset]. Same as [Smb2Pool.writeToHandle].
  Future<void> write(
    Uint8List data, {
    int offset = 0,
    Smb2CancelToken? cancelToken,
  }) =>
      _pool.writeToHandle(this, data, offset: offset, cancelToken: cancelToken);

  /// Closes the handle. Same as [Smb2Pool.closeHandle].
  Future<void> close() => _pool.closeHandle(this);

  static final _finalizer = Finalizer<_Leak>((leak) {
    leak.slot.files--;
    leak.worker.post(CloseHandle(leak.id));
  });
}

/// The slot of a handle, with the worker and id its file is open as, for the
/// finalizer (which must not keep the handle itself alive).
final class _Leak {
  Slot slot;
  Worker worker;
  int id;
  _Leak(this.slot, this.worker, this.id);
}

/// Package-private access to [Smb2PoolHandle] for the pool.
@internal
extension Smb2PoolHandleInternal on Smb2PoolHandle {
  /// A handle of [pool] for the [file] that [slot]'s worker opened.
  static Smb2PoolHandle create(
    Smb2Pool pool,
    Slot slot,
    Opened file,
    String path, {
    required bool writable,
    bool temporary = false,
    bool shareDelete = false,
  }) => Smb2PoolHandle._(
    pool,
    slot,
    file,
    path,
    writable: writable,
    temporary: temporary,
    shareDelete: shareDelete,
  );

  /// Whether the file is a temporary one of the pool's.
  bool get temporary => _temporary;

  /// Whether others may delete or rename the file meanwhile.
  bool get shareDelete => _shareDelete;

  /// The slot whose worker holds the file, or will once it is opened again.
  Slot get slot => _slot;

  /// Leaves the slot, whose worker is lost, for [other]: the file is opened
  /// again there.
  void moveTo(Slot other) {
    if (!_closed) {
      _slot.files--;
      other.files++;
    }
    _slot = _leak.slot = other;
    _wakeNext();
  }

  /// The worker-local id of the open file.
  int get id => _id;

  /// Whether the file is not open on the slot's worker, which took the place
  /// of the one that had it.
  bool get isStale => !identical(_worker, _slot.worker);

  /// Marks the handle closed and returns the calls started before, which
  /// the close waits for to be sent (see [started]); null when it was
  /// closed already.
  List<Future<void>>? markClosed() {
    if (_closed) return null;
    _closed = true;
    _slot.files--;
    Smb2PoolHandle._finalizer.detach(this);
    return waiting;
  }

  /// The worker and id to close the file on, once the calls started
  /// before the close are sent; null when the worker is gone, and the file
  /// went with it.
  (Worker, int)? get closeTarget => _worker.isUsable ? (_worker, _id) : null;

  /// The calls started and not sent yet (see [started]), as they are now.
  List<Future<void>> get waiting => [for (final c in _started) c.future];

  /// Registers a call that has to wait before it is sent (the check of
  /// its worker's line): a close that comes meanwhile is sent after it, as
  /// it would be had the call not waited. Call the function returned once
  /// the call is sent or has given up; calling it again does nothing.
  void Function() started() {
    final call = Completer<void>();
    _started.add(call);
    return () {
      if (_started.remove(call)) call.complete();
    };
  }

  /// Numbers a call on the handle: the calls are sent, and after a network
  /// failure sent again, in the order of their numbers. [leave] ends it.
  int enter() {
    final call = _nextCall++;
    _unsent.add(call);
    return call;
  }

  /// [call] was sent to the slot's current worker.
  void sentNow(int call) {
    _forget(call);
    (_sent[_slot.worker] ??= {}).add(call);
    _wakeNext();
  }

  /// [call] is over, whatever its outcome.
  void leave(int call) {
    _forget(call);
    _wakeNext();
  }

  void _forget(int call) {
    if (_unsent.remove(call)) return;
    _sent.removeWhere((_, calls) => calls.remove(call) && calls.isEmpty);
  }

  /// The oldest call that is not over nor with the slot's current worker.
  int? get _oldest {
    int? oldest = _unsent.firstOrNull;
    for (final MapEntry(key: worker, value: calls) in _sent.entries) {
      if (identical(worker, _slot.worker)) continue;
      if (oldest == null || calls.first < oldest) oldest = calls.first;
    }
    return oldest;
  }

  void _wakeNext() {
    if (_turns.isEmpty) return;
    final oldest = _oldest;
    if (oldest != null) _turns.remove(oldest)?.complete();
  }

  /// Whether every call made before [call] is over, or with the slot's
  /// current worker, which keeps their order.
  bool isTurn(int call) {
    final oldest = _oldest;
    return oldest == null || oldest >= call;
  }

  /// Completes once [isTurn] is true for [call].
  Future<void> turn(int call) =>
      isTurn(call) ? Future.value() : (_turns[call] ??= Completer()).future;

  /// Opens the file again on the slot's current worker, once for any
  /// number of concurrent callers. Fails with [Smb2ErrorType.io] when
  /// another file is at its path.
  Future<void> reopen(Future<Opened> Function(Worker worker) open) {
    final reopening = _reopening ??= () async {
      try {
        final worker = _slot.worker;
        final Opened(:id, :identity) = await open(worker);
        // The name of a temporary file is the pool's own: nobody makes
        // another there.
        if (!_temporary && !_identity.isStill(identity, writing: writable)) {
          worker.post(CloseHandle(id));
          throw Smb2Exception(
            'The file was replaced by another while it was open',
            type: Smb2ErrorType.io,
            path: path,
          );
        }
        if (_closed) {
          worker.post(CloseHandle(id));
          throw Smb2Exception(
            'The handle was closed while it was opened again',
            type: Smb2ErrorType.state,
            path: path,
          );
        }
        // Left open on a worker that lives, when the handle has moved on
        // from there.
        if (_worker.isUsable) _worker.post(CloseHandle(_id));
        _id = _leak.id = id;
        _worker = _leak.worker = worker;
        _identity = identity;
        return null;
      } catch (e) {
        return e;
      } finally {
        _reopening = null;
      }
    }();
    return reopening.then((e) {
      if (e != null) Error.throwWithStackTrace(e, StackTrace.current);
    });
  }
}

/// A file opened by [Smb2Pool.withFile], valid inside its callback.
///
/// {@category Reading and writing}
final class Smb2File {
  final Smb2Pool _pool;
  final Smb2PoolHandle _handle;
  final Smb2CancelToken? _cancelToken;

  /// Size in bytes when the file was opened (or the `knownSize` passed to
  /// [Smb2Pool.withFile]).
  final int size;

  /// Wraps an open pool handle for the callback of [Smb2Pool.withFile].
  @internal
  Smb2File(
    this._pool,
    this._handle,
    this.size, [
    this._cancelToken,
    this._head,
  ]);

  /// The first bytes of the file, which came with the open.
  final Uint8List? _head;

  /// The share-relative path of the file.
  String get path => _handle.path;

  /// Reads [length] bytes at [offset]: fewer only when the file ends first.
  /// Same as [Smb2Pool.readFromHandle], reconnecting when needed.
  ///
  /// The start of the file came with the open: a read there gives the bytes
  /// the file had then.
  Future<Uint8List> read({int offset = 0, required int length}) async {
    final head = _head;
    if (head == null ||
        _handle.isClosed ||
        offset < 0 ||
        length <= 0 ||
        offset >= head.length) {
      return _pool.readFromHandle(
        _handle,
        offset: offset,
        length: length,
        cancelToken: _cancelToken,
      );
    }
    _cancelToken?.throwIfCancelled(path: path);
    // Never offset + length, which may not fit an int.
    final kept = head.length - offset;
    if (length <= kept || head.length >= (_handle.size ?? size)) {
      return head.sublist(offset, offset + min(length, kept));
    }
    final rest = await _pool.readFromHandle(
      _handle,
      offset: head.length,
      length: length - kept,
      cancelToken: _cancelToken,
    );
    return Uint8List(kept + rest.length)
      ..setRange(0, kept, head, offset)
      ..setAll(kept, rest);
  }
}
