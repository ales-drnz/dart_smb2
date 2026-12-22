// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Files opened through a [Smb2Pool].
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../smb2_cancel_token.dart';
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import 'pool.dart';
import 'protocol.dart';
import 'worker.dart';

/// A worker slot of a pool: the worker serving it now, and how many times
/// it has been replaced.
@internal
final class Slot {
  /// The worker serving the slot now.
  Worker worker;

  /// How many times [worker] has been replaced.
  int generation = 0;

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

  /// A slot served by [worker].
  Slot(this.worker, {this.interactive = false});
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
/// a reconnect. Once closed it stays closed: closing it again does nothing,
/// and any other use throws a [Smb2Exception] of type
/// [Smb2ErrorType.state]. A handle dropped without being closed is closed
/// when it is garbage collected.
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

  final Slot _slot;
  int _generation;
  int _id;
  bool _closed = false;

  /// The file being opened again: completes with null, or with the error it
  /// failed with as a value, for the callers of any zone.
  Future<Object?>? _reopening;

  /// The calls started before a close and not sent yet (see
  /// [Smb2PoolHandleInternal.started]).
  final Set<Completer<void>> _started = {};

  /// The calls made and not sent yet, by number, oldest first.
  final Set<int> _unsent = {};

  /// The calls sent and not done yet, oldest first, by the
  /// [Slot.generation] of the worker each went to. One sent to a worker
  /// replaced since may come back, to be repeated.
  final Map<int, Set<int>> _sent = {};

  /// The calls that wait for those before them (see
  /// [Smb2PoolHandleInternal.turn]).
  final Map<int, Completer<void>> _turns = {};
  int _nextCall = 0;

  Smb2PoolHandle._(
    this._pool,
    this._slot,
    this._id,
    this.path, {
    required this.writable,
    this.size,
    bool temporary = false,
  }) : _temporary = temporary,
       _generation = _slot.generation {
    _finalizer.attach(this, _Leak(_slot.worker, _id), detach: this);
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

  static final _finalizer = Finalizer<_Leak>(
    (leak) => leak.worker.post(CloseHandle(leak.id)),
  );
}

/// The worker and id of a handle, for the finalizer (which must not keep
/// the handle itself alive).
final class _Leak {
  final Worker worker;
  final int id;
  const _Leak(this.worker, this.id);
}

/// Package-private access to [Smb2PoolHandle] for the pool.
@internal
extension Smb2PoolHandleInternal on Smb2PoolHandle {
  /// A handle of [pool] on [slot] for the worker-local [id], with the
  /// [size] of the file when it was opened for reading.
  static Smb2PoolHandle create(
    Smb2Pool pool,
    Slot slot,
    int id,
    String path, {
    required bool writable,
    int? size,
    bool temporary = false,
  }) => Smb2PoolHandle._(
    pool,
    slot,
    id,
    path,
    writable: writable,
    size: size,
    temporary: temporary,
  );

  /// Whether the file is a temporary one of the pool's.
  bool get temporary => _temporary;

  /// The slot whose worker holds the file.
  Slot get slot => _slot;

  /// The worker-local id of the open file.
  int get id => _id;

  /// Whether the slot's worker was replaced since the file was opened.
  bool get isStale => _generation != _slot.generation;

  /// Marks the handle closed and returns the calls started before, which
  /// the close waits for to be sent (see [started]); null when it was
  /// closed already.
  List<Future<void>>? markClosed() {
    if (_closed) return null;
    _closed = true;
    Smb2PoolHandle._finalizer.detach(this);
    return waiting;
  }

  /// The worker and id to close the file on, once the calls started
  /// before the close are sent; null when the worker was replaced, and the
  /// file went with it.
  (Worker, int)? get closeTarget => isStale ? null : (_slot.worker, _id);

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
    (_sent[_slot.generation] ??= {}).add(call);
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
    for (final MapEntry(key: generation, value: calls) in _sent.entries) {
      if (generation == _slot.generation) continue;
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
  /// number of concurrent callers.
  Future<void> reopen(Future<int> Function(Worker worker) open) {
    final reopening = _reopening ??= () async {
      try {
        final worker = _slot.worker;
        final generation = _slot.generation;
        final id = await open(worker);
        if (_closed) {
          worker.post(CloseHandle(id));
          throw Smb2Exception(
            'The handle was closed while it was opened again',
            type: Smb2ErrorType.state,
            path: path,
          );
        }
        _id = id;
        _generation = generation;
        Smb2PoolHandle._finalizer
          ..detach(this)
          ..attach(this, _Leak(worker, id), detach: this);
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
  Smb2File(this._pool, this._handle, this.size, [this._cancelToken]);

  /// The share-relative path of the file.
  String get path => _handle.path;

  /// Reads [length] bytes at [offset]: fewer only when the file ends first.
  /// Same as [Smb2Pool.readFromHandle], reconnecting when needed.
  Future<Uint8List> read({int offset = 0, required int length}) =>
      _pool.readFromHandle(
        _handle,
        offset: offset,
        length: length,
        cancelToken: _cancelToken,
      );
}
