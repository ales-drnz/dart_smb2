// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The main isolate's proxy for one worker isolate.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../ffi/wake.dart';
import '../smb2_cancel_token.dart';
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import 'buffers.dart';
import 'protocol.dart';
import 'worker_main.dart';

/// How far ahead the wall clock is, as after a sleep of the device: moved by
/// the tests of the idle check, instead of waiting.
@visibleForTesting
Duration debugClockAhead = Duration.zero;

DateTime _now() => DateTime.now().add(debugClockAhead);

/// One worker isolate: its connection, the requests it is serving, and
/// the replies nobody waits for any more.
///
/// Requests run one at a time, in the order sent; a pipelined worker keeps
/// many in flight, and may answer them in another order (pipeline.dart).
/// Every reply comes back on one port and is matched to its request by id.
///
/// The native buffer of a write, or of a read into a buffer, belongs to this
/// side: the request holds it until the reply arrives, the request is never
/// sent, or the isolate has exited, and only then lets it go — never while
/// the worker may still be using it.
final class Worker {
  final Isolate _isolate;
  final RawReceivePort _port;
  final SendPort _commands;

  /// The id of its session on the server: what the worker that takes its
  /// place after a drop closes there. 0 when it is not known, or when the
  /// server may have given it to another client since.
  int session;

  /// The wake-up channel of a pipelined worker, signalled after each
  /// request; closed once the isolate has exited.
  WakeChannel? _wake;

  /// What interrupts the call of a sync worker: a cancellation writes
  /// the id of its call (see [Init.interruptFd]); closed once the isolate
  /// has exited. Null for a pipelined worker, whose calls do not block.
  WakeChannel? _interrupt;

  /// Where a cancellation writes the id of its call, for the worker to
  /// skip it if it has not started (see [Init.cancelFd]); closed once the
  /// isolate has exited.
  WakeChannel? _cancels;

  final Map<int, _Pending<Object?>> _pending = {};

  /// Requests whose caller gave up (cancelled): their replies are freed on
  /// arrival.
  final Map<int, _Abandoned> _abandoned = {};

  /// Buffers of requests the isolate never answered: released once it has
  /// exited.
  final List<NativeChunk> _orphans = [];
  int _nextId = 1;

  /// When the last request was sent or the last reply came: by the wall
  /// clock, which goes on while the device sleeps, as a monotonic clock
  /// does not on every platform (Android, iOS).
  DateTime _active = _now();

  /// How long the worker has had nothing to do, the device's sleep
  /// included: zero while it has a request.
  Duration get idleFor {
    if (load != 0) return Duration.zero;
    final idle = _now().difference(_active);
    // A clock set back is no idleness.
    return idle.isNegative ? Duration.zero : idle;
  }

  /// Whether a call its caller cancelled was cut short, and nothing was
  /// answered since: the server may still be running it.
  bool get interrupted => _interrupted;
  bool _interrupted = false;

  bool _dead = false;
  bool _exited = false;
  Completer<void>? _closing;

  Worker._(
    this._isolate,
    this._port,
    this._commands,
    this.session,
    this._wake,
    this._interrupt,
    this._cancels,
  );

  /// Workers spawning or alive, in this isolate. For tests that check
  /// nothing outlives a pool.
  @visibleForTesting
  static int debugAlive = 0;

  /// Makes the next spawned workers exit before connecting, as a crash
  /// would. For tests.
  @visibleForTesting
  static bool debugExitBeforeConnect = false;

  /// Makes the next spawned workers never answer, as a hung isolate would.
  /// For tests.
  @visibleForTesting
  static bool debugNeverReady = false;

  /// How long a spawn waits beyond the connection timeout for an isolate
  /// that never answers. Shortened by tests.
  @visibleForTesting
  static Duration debugSpawnMargin = const Duration(seconds: 15);

  /// Write buffers freed so far, in this isolate. For tests that check
  /// every buffer is freed exactly once.
  @visibleForTesting
  static int debugBuffersFreed = 0;

  /// Read buffers of abandoned requests freed so far, in this isolate. For
  /// tests.
  @visibleForTesting
  static int debugReadBuffersFreed = 0;

  /// Spawns started so far, in this isolate. For tests.
  @visibleForTesting
  static int debugSpawns = 0;

  /// The bytes of reads a pipelined worker keeps in flight at most, fixed;
  /// null (the default) sizes them to the link. For tests and
  /// measurements.
  @visibleForTesting
  static int? debugReadWindow;

  /// The largest sub-read of a pipelined worker. For tests and
  /// measurements.
  @visibleForTesting
  static int debugSubRead = pipelineSubRead;

  /// Makes the next spawned workers fail to connect with this error, as the
  /// server would. For tests.
  @visibleForTesting
  static Smb2Exception? debugConnectFailure;

  /// Called when the worker is lost without the caller of a pending
  /// request learning it: the isolate died while not closing, or a request
  /// whose caller cancelled failed with a network failure. The pool
  /// reconnects the slot.
  void Function()? onLost;

  /// Called when a caller gives up on a request that changes the share, with
  /// what completes once the worker is done with it, or gone.
  void Function(Mutation request, Future<void> ended)? onAbandoned;

  /// Called when a listing of the directory at `path` is back and the server
  /// has not closed it yet, before the caller has the listing, with what
  /// completes once it has, or once the worker is gone.
  void Function(String path, Future<void> closed)? onListed;

  /// The directories listed that the server is still closing, by the id of
  /// the listing.
  final Map<int, Completer<void>> _closingDirs = {};

  void _holdListed(int id, Request<Object?>? request) {
    final path = switch (request) {
      ListDirectory(:final path) || ListDirectoryIds(:final path) => path,
      _ => null,
    };
    if (path == null) return;
    final closed = _closingDirs[id] = Completer<void>();
    onListed?.call(path, closed.future);
  }

  /// Whether the isolate has exited, or [close] was called.
  bool get isDead => _dead;

  /// Whether the worker takes requests: not dead and not closing.
  bool get isUsable => !_dead && _closing == null;

  /// Requests sent and not answered yet, those whose caller cancelled
  /// included: the worker still runs them, in order.
  int get load => _pending.length + _abandoned.length;

  /// Whether one of the requests of [load] is neither [Interactive] nor a
  /// [Probe]: a part of a transfer, which a short call would wait for.
  bool get inTransfer =>
      _pending.values.any((p) => _isTransfer(p.request)) ||
      _abandoned.values.any((a) => _isTransfer(a.request));

  static bool _isTransfer(Request<Object?> r) =>
      !r.isInteractive && r is! Probe;

  /// Spawns a worker and waits until it is connected.
  ///
  /// Throws the connection's own [Smb2Exception] (auth, not found, ...)
  /// when it fails, and one of type [Smb2ErrorType.connection] when the
  /// isolate dies first, for example because libsmb2 cannot be loaded.
  /// When [abort] is cancelled first, the isolate is killed and the spawn
  /// fails with a [Smb2ErrorType.state] error. The server closes the
  /// session [previousSession], one that was lost, at the logon. A pipelined
  /// worker takes the place [line] on its pool's [board] (window.dart).
  static Future<Worker> spawn(
    ConnectParams params, {
    Smb2CancelToken? abort,
    int previousSession = 0,
    int board = 0,
    int line = 0,
  }) async {
    debugAlive++;
    debugSpawns++;
    try {
      final failure = debugConnectFailure;
      if (failure != null) {
        // As long as a login's round trips.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        throw failure;
      }
      return await _spawn(params, abort, previousSession, board, line);
    } catch (_) {
      debugAlive--;
      rethrow;
    }
  }

  static WakeChannel _openChannel(String what) {
    try {
      return WakeChannel.open();
    } catch (e) {
      throw Smb2Exception(
        'Cannot make the $what channel of a worker: $e',
        type: Smb2ErrorType.state,
        cause: e,
      );
    }
  }

  static Future<Worker> _spawn(
    ConnectParams params,
    Smb2CancelToken? abort,
    int previousSession,
    int board,
    int line,
  ) async {
    final first = Completer<Object?>();
    // A pipelined worker's wake-up channel, or a sync worker's interrupt.
    final channel = _openChannel('wake-up');
    final WakeChannel cancels;
    try {
      cancels = _openChannel('cancel');
    } catch (_) {
      channel.close();
      rethrow;
    }
    final wake = params.pipelined ? channel : null;
    final interrupt = params.pipelined ? null : channel;
    final port = RawReceivePort((Object? m) {
      if (!first.isCompleted) first.complete(m);
    }, 'dart_smb2 worker replies');
    Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        workerMain,
        Init(
          port.sendPort,
          params,
          exitBeforeConnect: debugExitBeforeConnect,
          neverReady: debugNeverReady,
          wakeFd: wake?.readFd,
          readWindow: debugReadWindow,
          subRead: debugSubRead,
          interruptFd: interrupt?.readFd,
          cancelFd: cancels.readFd,
          previousSession: previousSession,
          board: board,
          line: line,
        ),
        onExit: port.sendPort,
        onError: port.sendPort,
        debugName: 'dart_smb2 worker',
      );
    } catch (e) {
      port.close();
      channel.close();
      cancels.close();
      throw Smb2Exception(
        'Cannot spawn a worker isolate: $e',
        type: Smb2ErrorType.state,
        cause: e,
      );
    }

    // The connect itself is bounded by params.timeout inside libsmb2; this
    // is a margin for an isolate that never answers at all. Without a
    // timeout the connect may take as long as it needs, and so may this.
    final connectTimeout = params.connectTimeout ?? params.timeout;
    final limit = connectTimeout > Duration.zero
        ? connectTimeout + debugSpawnMargin
        : null;
    // The abort is a token so the listener goes away with the spawn.
    final unregister =
        abort?.register(() {
          if (!first.isCompleted) first.complete(_aborted);
        }) ??
        _noop;
    if (abort != null && abort.isCancelled && !first.isCompleted) {
      first.complete(_aborted);
    }
    Object? reply;
    try {
      reply = await (limit == null
          ? first.future
          : first.future.timeout(limit));
    } on TimeoutException {
      reply = _timedOut;
    } finally {
      unregister();
    }

    if (reply is Ready) {
      final worker = Worker._(
        isolate,
        port,
        reply.commands,
        reply.session,
        wake,
        interrupt,
        cancels,
      );
      port.handler = worker._receive;
      return worker;
    }

    if (identical(reply, _aborted)) {
      _reap(isolate, port, channel, wake: wake != null, cancels: cancels);
    } else {
      isolate.kill(priority: Isolate.immediate);
      port.close();
      // A worker polls its channel, or has a call interrupted by it, only
      // once it is Ready.
      channel.close();
      cancels.close();
    }
    throw _notReady(reply, limit);
  }

  /// Lets a worker whose spawn was aborted end on its own, instead of
  /// killing it: a kill lands only once its connect returns, and then runs
  /// nothing more, so a connect that succeeded would leave its socket, its
  /// session on the server and its context behind. Once it is [Ready] it
  /// is sent a [Close], which logs off; its channels are closed once it
  /// has exited. One that has not exited within [reapLimit] is killed.
  static void _reap(
    Isolate isolate,
    RawReceivePort port,
    WakeChannel channel, {
    required bool wake,
    required WakeChannel cancels,
  }) {
    late final Timer limit;
    void gone() {
      limit.cancel();
      port.close();
      channel.close();
      cancels.close();
    }

    limit = Timer(reapLimit, () {
      isolate.kill(priority: Isolate.immediate);
      gone();
    });
    port.handler = (Object? m) {
      switch (m) {
        case Ready(:final commands):
          commands.send(const Call(0, Close()));
          if (wake) channel.signal();
        case null:
          // onExit.
          gone();
        default:
        // A Failure, or onError's [error, stack]: onExit follows.
      }
    };
  }

  /// How long a worker whose spawn was aborted has to end on its own: its
  /// connect, bounded by its timeout, and its logoff.
  @visibleForTesting
  static Duration reapLimit = const Duration(seconds: 90);

  /// Why a worker that answered [reply] to its connect, instead of [Ready],
  /// is not one: [limit] is the wait [_spawn] gave it.
  static Smb2Exception _notReady(Object? reply, Duration? limit) =>
      switch (reply) {
        _aborted => const Smb2Exception(
          'The pool closed while the worker was connecting',
          type: Smb2ErrorType.state,
        ),
        Failure() => reply.toException(),
        _timedOut => Smb2Exception(
          'The worker did not connect within $limit',
          type: Smb2ErrorType.timeout,
        ),
        // onError delivers [error, stack]; onExit delivers null after it.
        List<Object?>(:final first) => Smb2Exception(
          'The worker isolate failed while connecting: $first',
          type: Smb2ErrorType.connection,
          cause: first,
        ),
        _ => Smb2Exception(
          'The worker isolate exited while connecting',
          type: Smb2ErrorType.connection,
          cause: reply,
        ),
      };

  /// Sends [request] and returns its result. Byte results arrive as
  /// [Uint8List]s over the worker's native buffers, without a copy.
  ///
  /// When [cancelToken] is cancelled first, completes with the
  /// cancellation at once; the worker still finishes the request, and its
  /// result is freed (a handle it opened is closed). A [Settled] request
  /// completes when the worker is done with it.
  ///
  /// The native [buffer] of a [Write] stays this side's: it is freed here
  /// when the reply arrives, at once when the request is not sent, and
  /// once the isolate has exited when the worker never answers. A [chunk]
  /// in its place is a hold the request takes over and releases the same
  /// way, except that a [Fills] that succeeds passes it to the caller in
  /// its [FilledChunk].
  ///
  /// Once [close] has started, fails at once with a
  /// [Smb2ErrorType.connection] error, like a dead worker: the worker
  /// would never run the request.
  Future<T> call<T>(
    Request<T> request, {
    int? buffer,
    NativeChunk? chunk,
    Smb2CancelToken? cancelToken,
    String? path,
  }) {
    assert(buffer == null || chunk == null, 'a buffer or a chunk, not both');
    return _send(
      request,
      chunk: chunk ?? (buffer == null ? null : _single(buffer, request)),
      cancelToken: cancelToken,
      path: path,
    );
  }

  Future<T> _send<T>(
    Request<T> request, {
    NativeChunk? chunk,
    Smb2CancelToken? cancelToken,
    String? path,
    bool closing = false,
  }) {
    assert(
      (request is Write || request is Fills) == (chunk != null),
      'a buffer goes with a write or a fill, and only with one',
    );
    if (cancelToken != null && cancelToken.isCancelled) {
      chunk?.release();
      return Future.error(cancelToken.cancelledException(path: path));
    }
    if (_dead || (_closing != null && !closing)) {
      chunk?.release();
      return Future.error(_gone(path));
    }
    final id = _nextId++;
    _active = _now();
    final pending = _Pending<T>(request, path, chunk);
    _pending[id] = pending;
    if (cancelToken != null) {
      pending.unregister = cancelToken.register(() {
        if (request is Settled) {
          // Its caller still waits: skipped if it has not started.
          if (_wake != null) post(AbortCall(id));
          _cancels?.signalToken(id);
          return;
        }
        if (_pending.remove(id) == null) return;
        final abandoned = _abandoned[id] = _Abandoned(request, chunk);
        if (request case final Mutation mutation) {
          onAbandoned?.call(mutation, abandoned.ended.future);
        }
        // A pipelined worker stops what it has not sent of the call: the
        // sub-reads of a read, or the call itself while it waits its turn.
        if (_wake != null && abortable(request)) post(AbortCall(id));
        // The worker skips the call if it has not started it; a sync one
        // interrupts it if it is the call in progress (libsmb2 drops the
        // id of any other).
        _cancels?.signalToken(id);
        _interrupt?.signalToken(id);
        pending.completer.completeError(
          cancelToken.cancelledException(path: path),
        );
      });
    }
    _commands.send(Call(id, request, chunk?.address));
    _wake?.signal();
    return pending.completer.future;
  }

  /// Sends [request], which carries no buffer, without waiting for a
  /// reply.
  void post(Request<Object?> request) {
    if (_dead) return;
    _commands.send(Call(0, request));
    _wake?.signal();
  }

  void _receive(Object? message) {
    switch (message) {
      case DirClosed(:final id):
        _closingDirs.remove(id)?.complete();
      case Reply(:final id, :final value, :final closing):
        _active = _now();
        if (closing && !_dead) {
          _holdListed(id, _pending[id]?.request ?? _abandoned[id]?.request);
        }
        final pending = _pending.remove(id);
        if (pending == null) {
          final abandoned = _abandoned.remove(id);
          abandoned?.chunk?.release();
          _dispose(abandoned?.request, value);
          abandoned?.ended.complete();
          return;
        }
        _interrupted = false;
        pending.unregister?.call();
        if (_dead) {
          pending.chunk?.release();
          _dispose(pending.request, value);
        } else if (pending.request is Fills) {
          // The hold goes to the caller with the bytes.
          pending.complete(FilledChunk(pending.chunk!, value! as int));
        } else {
          pending.chunk?.release();
          pending.complete(_unwrap(value));
        }
      case Failure(:final id):
        _active = _now();
        final abandoned = _abandoned.remove(id);
        abandoned?.chunk?.release();
        abandoned?.ended.complete();
        if (abandoned != null) _interrupted = true;
        if (abandoned != null && message.toException().isNetworkFailure) {
          onLost?.call();
        }
        final pending = _pending.remove(id);
        pending?.chunk?.release();
        pending?.unregister?.call();
        pending?.completer.completeError(message.toException());
      case null:
        // onExit: the isolate is gone, and with it any use of the buffers.
        final unexpected = !_dead && _closing == null;
        _markDead(null);
        if (unexpected) onLost?.call();
        _exited = true;
        _releaseOrphans();
        _port.close();
        _wake?.close();
        _wake = null;
        _interrupt?.close();
        _interrupt = null;
        _cancels?.close();
        _cancels = null;
      default:
        // onError ([error, stack]): the isolate is ending; onExit follows.
        final unexpected = !_dead && _closing == null;
        _markDead(message);
        if (unexpected) onLost?.call();
    }
  }

  /// Asks the worker to close its handles and log off, then ends the
  /// isolate. The logoff gets 5 seconds; a worker stuck in a call is
  /// killed. Requests sent before it finish first; requests still pending
  /// when the worker is killed fail with a [Smb2ErrorType.connection]
  /// error, and their buffers are freed once the isolate has exited. A read
  /// the worker was in the middle of when killed loses its buffer.
  ///
  /// Without [logoff] the worker only closes its socket: for a line that
  /// answers nothing, where the logoff would wait for the 5 seconds.
  Future<void> close({bool logoff = true}) async {
    if (_closing != null) return _closing!.future;
    final closing = _closing = Completer<void>();
    if (!_dead) {
      try {
        await _send(
          Close(logoff: logoff),
          closing: true,
        ).timeout(const Duration(seconds: 5));
      } catch (_) {
        // Dead, stuck or failing: kill it below either way.
      }
    }
    _isolate.kill(priority: _killPriority);
    _markDead(null);
    closing.complete();
  }

  /// How a worker is killed. A pipelined one between two events: an
  /// immediate kill lands in whatever Dart code runs, a callback that
  /// libsmb2 calls from inside smb2_service() included, and the next
  /// callback of that call aborts the VM as the isolate unwinds. Between
  /// events nothing of libsmb2 is on its stack; one stuck in a call is
  /// stopped no later than an immediate kill would be, which waits for
  /// the call to return too.
  int get _killPriority =>
      _wake != null ? Isolate.beforeNextEvent : Isolate.immediate;

  /// Ends the isolate without the logoff, as a crash would. For tests.
  @visibleForTesting
  void killForTest() {
    _isolate.kill(priority: _killPriority);
    _markDead(null);
  }

  /// Buffers held for requests the isolate has not answered. For tests.
  @visibleForTesting
  int get debugHeldBuffers =>
      _orphans.length +
      _pending.values.where((p) => p.chunk != null).length +
      _abandoned.values.where((a) => a.chunk != null).length;

  void _releaseOrphans() {
    for (final c in _orphans) {
      c.release();
    }
    _orphans.clear();
  }

  void _markDead(Object? cause) {
    if (_dead) return;
    _dead = true;
    debugAlive--;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final p in pending) {
      if (p.chunk != null) _orphans.add(p.chunk!);
      p.unregister?.call();
      p.completer.completeError(_gone(p.path, cause));
    }
    for (final a in _abandoned.values) {
      if (a.chunk != null) _orphans.add(a.chunk!);
      a.ended.complete();
    }
    _abandoned.clear();
    for (final c in _closingDirs.values) {
      c.complete();
    }
    _closingDirs.clear();
    if (_exited) {
      _releaseOrphans();
    } else {
      // Wait for onExit to free the orphans, without keeping this isolate
      // alive for a worker that never exits.
      _port.keepIsolateAlive = false;
    }
  }

  Smb2Exception _gone(String? path, [Object? cause]) => Smb2Exception(
    'The worker isolate is gone',
    type: Smb2ErrorType.connection,
    path: path,
    cause: cause,
  );

  /// Frees what an abandoned request returned.
  void _dispose(Request<Object?>? request, Object? value) {
    switch (value) {
      case NativeBytes(:final address) when address != 0:
        malloc.free(Pointer<Uint8>.fromAddress(address));
        debugReadBuffersFreed++;
      case final int id when request is OpensHandle:
        post(CloseHandle(id));
      case (final int id, int _) when request is OpenWithSize:
        post(CloseHandle(id));
      case (final int id, final NativeBytes bytes, int _)
          when request is OpenRead:
        post(CloseHandle(id));
        _dispose(null, bytes);
      case (final int source, final int target, int _) when request is OpenCopy:
        post(CloseHandle(source));
        post(CloseHandle(target));
    }
  }
}

/// The reply a spawn gets when it is aborted.
const Object _aborted = #aborted;

/// The reply a spawn gets when the worker never answers.
const Object _timedOut = #timedOut;

/// Wraps a [NativeBytes] reply as a [Uint8List] that frees the buffer when
/// it is collected.
Object? _unwrap(Object? value) => switch (value) {
  NativeBytes(:final length) when length == 0 => Uint8List(0),
  NativeBytes(:final address, :final length) => Pointer<Uint8>.fromAddress(
    address,
  ).asTypedList(length, finalizer: malloc.nativeFree),
  // An [OpenRead]'s answer: the handle, the bytes and the size.
  (final int id, final NativeBytes bytes, final int size) => (
    id,
    _unwrap(bytes)! as Uint8List,
    size,
  ),
  _ => value,
};

/// The `malloc` [buffer] of [request] as a chunk of one holder, the
/// request, which frees it.
NativeChunk _single(int buffer, Request<Object?> request) =>
    NativeChunk.single(buffer, switch (request) {
      Write(:final length) || Fills(:final length) => length,
      _ => 0,
    }, _free);

/// The `malloc` buffer at [address] as a chunk of one holder, freed as
/// [Worker] frees a write buffer once released.
@internal
NativeChunk singleChunk(int address, int length) =>
    NativeChunk.single(address, length, _free);

void _free(int buffer) {
  malloc.free(Pointer<Uint8>.fromAddress(buffer));
  Worker.debugBuffersFreed++;
}

void _noop() {}

final class _Pending<T> {
  final Request<T> request;
  final String? path;
  final NativeChunk? chunk;
  final Completer<T> completer = Completer<T>();
  void Function()? unregister;
  _Pending(this.request, this.path, this.chunk);

  void complete(Object? value) => completer.complete(value as T);
}

final class _Abandoned {
  final Request<Object?> request;
  final NativeChunk? chunk;
  final Completer<void> ended = Completer();
  _Abandoned(this.request, this.chunk);
}
