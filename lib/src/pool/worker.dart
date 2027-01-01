// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The proxy, on the pool's isolate, for one worker isolate.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../client/pool_io.dart' show firstRead;
import '../ffi/owned_list.dart';
import '../ffi/wake.dart';
import '../smb2_cancel_token.dart';
import '../smb2_client.dart' show firstRead;
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import 'buffers.dart';
import 'file_identity.dart';
import 'protocol.dart';
import 'worker_main.dart';

/// How far ahead the wall clock is, as after a sleep of the device: moved by
/// the tests of the idle check, instead of waiting.
@visibleForTesting
Duration debugClockAhead = Duration.zero;

DateTime _now() => DateTime.now().add(debugClockAhead);

/// A time a worker had something to do.
@internal
typedef WorkSpan = ({DateTime from, DateTime to});

/// Which of the workers whose last times at work are [spans], all with
/// nothing to do now, has the connection to use next.
///
/// The one used last: after a rest of some 200 ms the TCP of the server
/// starts again from a few packets, and a reply longer than those takes more
/// round trips. When others worked next to it, at least half as long, the
/// first of them to end: they shared a burst, as the covers of a folder, and
/// the last to end is the one whose TCP sends the least at once.
@internal
int readiest(List<WorkSpan> spans) {
  var last = 0;
  for (var i = 1; i < spans.length; i++) {
    if (spans[i].to.isAfter(spans[last].to)) last = i;
  }
  final (:from, :to) = spans[last];
  var first = last;
  for (var i = 0; i < spans.length; i++) {
    final s = spans[i];
    if (s.to.isAfter(from) &&
        s.to.difference(s.from) * 2 >= to.difference(from) &&
        to.difference(s.to) < _rest &&
        s.to.isBefore(spans[first].to)) {
      first = i;
    }
  }
  return first;
}

/// After how long a rest the TCP of a server starts again from a few packets.
const Duration _rest = Duration(milliseconds: 200);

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
  /// Null for an [Worker.absent] one, as the next two.
  final Isolate? _isolate;
  final RawReceivePort? _port;
  final SendPort? _commands;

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

  /// The last time the server sent it data: reads and listings alone, as an
  /// echo or a write leaves the TCP of the server as it was.
  WorkSpan get lastWork => (from: _dataFrom, to: _dataTo);
  DateTime _dataFrom = _now();
  DateTime _dataTo = _now();

  /// Whether the server has sent it no data for so long that its TCP has
  /// begun to slow down ([_rest]).
  bool get hasRested => _now().difference(_dataTo) >= _rest;

  /// Whether the last data it got was a whole file, or a range, of more than
  /// one request: what the line lost meanwhile still slows its TCP down.
  bool get endedLong => _endedLong;
  bool _endedLong = false;

  static bool _isLong(Request<Object?> r, Object? value) =>
      (r is ReadFile || r is ReadRange) &&
      value is NativeBytes &&
      value.length > firstRead;

  static bool _bringsData(Request<Object?> r) => switch (r) {
    ReadFile() ||
    ReadRange() ||
    OpenRead() ||
    ReadHandle() ||
    ReadHandleInto() ||
    ListDirectory() ||
    ListDirectoryIds() => true,
    _ => false,
  };

  /// When the worker last answered, or was given a request with none before
  /// it.
  DateTime _heard = _now();

  /// How long the oldest thing asked of the worker has gone without any
  /// answer coming; zero while it has nothing to do.
  Duration get silentFor {
    if (load == 0) return Duration.zero;
    final silent = _now().difference(_heard);
    return silent.isNegative ? Duration.zero : silent;
  }

  /// The answers that came so far.
  int answers = 0;

  /// The calls that ran to their end so far: with them a sync worker reads the
  /// late replies of the ones cut short before.
  int completed = 0;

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

  bool _dead;
  bool _exited;
  Completer<void>? _closing;

  Worker._(
    this._isolate,
    this._port,
    this._commands,
    this.session,
    this._wake,
    this._interrupt,
    this._cancels,
  ) : _dead = false,
      _exited = false;

  /// The place of a worker that is still to connect: it takes no request, as
  /// one that is gone.
  Worker.absent()
    : _isolate = null,
      _port = null,
      _commands = null,
      session = 0,
      _dead = true,
      _exited = true;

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

  /// Makes the next spawned workers fail to connect with this error, as the
  /// server would. For tests.
  @visibleForTesting
  static Smb2Exception? debugConnectFailure;

  /// How many more spawns [debugConnectFailure] lets connect. For tests.
  @visibleForTesting
  static int debugConnectsLeft = 0;

  /// Called when the worker is lost without the caller of a pending
  /// request learning it: the isolate died while not closing, or a request
  /// whose caller cancelled failed with a network failure. The pool
  /// reconnects the slot.
  void Function()? onLost;

  /// Called when a caller gives up on a request that changes the share or
  /// opens a file, with what completes once the worker is done
  /// with it, or gone.
  void Function(Request<Object?> request, Future<void> ended)? onAbandoned;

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

  /// Whether no request of [load] changes anything on the share.
  bool get onlyReads =>
      _pending.values.every((p) => p.request.onlyReads) &&
      _abandoned.values.every((a) => a.request.onlyReads);

  /// Whether all of [load] are closes of files that were only read, on
  /// which nobody loses anything when they are cut short.
  bool get onlyCloses =>
      _pending.values.every((p) => p.request is CloseHandle) &&
      _abandoned.isEmpty &&
      onlyReads;

  /// Completes with the next answer, or once the worker is gone.
  Future<void> get nextAnswer =>
      _dead ? Future.value() : (_nextAnswer ??= Completer<void>()).future;
  Completer<void>? _nextAnswer;

  /// How often [sendAgain] has cut short the same call of those pending.
  int get cuts => _pending.values.fold(0, (n, p) => max(n, p.cuts));

  /// The requests that [sendAgain] cut short, whose failure is not their
  /// caller's.
  final Set<int> _again = {};

  /// Cuts short the calls of a sync worker, which [onlyReads], and sends
  /// each again once the worker has let go of it: what is sent meanwhile goes
  /// ahead of them. The connection stays up. Returns whether it did: not for
  /// a pipelined worker, which is not held by its calls.
  bool sendAgain() {
    final interrupt = _interrupt, cancels = _cancels;
    if (interrupt == null || cancels == null || !onlyReads) return false;
    for (final MapEntry(key: id, value: pending) in _pending.entries) {
      pending.cuts++;
      _again.add(id);
      cancels.signalToken(id);
      interrupt.signalToken(id);
    }
    return true;
  }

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
      if (failure != null && debugConnectsLeft-- <= 0) {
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
          commands.send(Call(0, const Close()));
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
  /// The [chunk] of a [Write] or a [Fills] is a hold the request takes over.
  /// It is released here when the reply arrives, at once when the request
  /// is not sent, and once the isolate has exited when the worker never
  /// answers; a [Fills] that succeeds passes it to the caller in its
  /// [FilledChunk].
  ///
  /// Once [close] has started, fails at once with a
  /// [Smb2ErrorType.connection] error, like a dead worker: the worker
  /// would never run the request.
  Future<T> call<T>(
    Request<T> request, {
    NativeChunk? chunk,
    Smb2CancelToken? cancelToken,
    String? path,
  }) => _send(request, chunk: chunk, cancelToken: cancelToken, path: path);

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
    if (load == 0) _heard = _active;
    if (_bringsData(request) &&
        !_pending.values.any((p) => _bringsData(p.request))) {
      _dataFrom = _active;
    }
    final pending = _Pending<T>(id, request, path, chunk);
    _pending[id] = pending;
    if (cancelToken != null) {
      pending.unregister = cancelToken.register(() {
        final id = pending.id;
        if (request is Settled) {
          // Its caller still waits: skipped if it has not started.
          _cancels?.signalToken(id);
          if (_wake != null) post(AbortCall(id));
          return;
        }
        if (_pending.remove(id) == null) return;
        final abandoned = _abandoned[id] = _Abandoned(request, chunk);
        if (request is Mutation || request.opens != null) {
          onAbandoned?.call(request, abandoned.ended.future);
        }
        // The worker skips the call if it has not started it; a sync one
        // interrupts it if it is the call in progress (libsmb2 drops the
        // id of any other).
        _cancels?.signalToken(id);
        _interrupt?.signalToken(id);
        // A pipelined worker stops what it has not sent of the call: the
        // sub-reads of a read, or the call itself while it waits its turn,
        // a change too.
        if (_wake != null) post(AbortCall(id));
        pending.completer.completeError(
          cancelToken.cancelledException(path: path),
        );
      });
    }
    _commands!.send(Call(id, request, chunk?.address));
    _wake?.signal();
    return pending.completer.future;
  }

  /// Sends [request], which carries no buffer, without waiting for a
  /// reply.
  void post(Request<Object?> request) {
    if (_dead) return;
    _commands!.send(Call(0, request));
    _wake?.signal();
  }

  void _receive(Object? message) {
    switch (message) {
      case Reply(:final id, :final value):
        completed++;
        _noteAnswer();
        _again.remove(id);
        final pending = _pending.remove(id);
        if (pending == null) {
          final abandoned = _abandoned.remove(id);
          abandoned?.chunk?.release();
          _dispose(value, () => abandoned?.ended.complete());
          return;
        }
        _interrupted = false;
        if (_bringsData(pending.request)) {
          _dataTo = _active;
          _endedLong = _isLong(pending.request, value);
        }
        pending.unregister?.call();
        if (_dead) {
          pending.chunk?.release();
          _dispose(value);
        } else if (pending.request is Fills) {
          // The hold goes to the caller with the bytes.
          pending.complete(FilledChunk(pending.chunk!, value! as int));
        } else {
          pending.chunk?.release();
          pending.complete(_unwrap(value));
        }
      case Failure(:final id):
        _noteAnswer();
        var e = message.toException();
        if (_again.remove(id) && e.isCancelled) {
          if (_requeue(id)) return;
          // Closing: its caller cancelled nothing.
          if (_pending[id]?.path case final path) e = _gone(path);
        }
        final abandoned = _abandoned.remove(id);
        abandoned?.chunk?.release();
        abandoned?.ended.complete();
        if (abandoned != null) _interrupted = true;
        if (abandoned != null && e.isNetworkFailure) {
          onLost?.call();
        }
        final pending = _pending.remove(id);
        pending?.chunk?.release();
        pending?.unregister?.call();
        pending?.completer.completeError(e);
      case null:
        // onExit: the isolate is gone, and with it any use of the buffers.
        final unexpected = !_dead && _closing == null;
        _markDead(null);
        if (unexpected) onLost?.call();
        _exited = true;
        _releaseOrphans();
        _port?.close();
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

  void _noteAnswer() {
    _active = _heard = _now();
    answers++;
    _nextAnswer?.complete();
    _nextAnswer = null;
  }

  /// Sends the request [id], which [sendAgain] cut short, again under a new
  /// id; false when nobody waits for it any more, or the worker is closing.
  bool _requeue(int id) {
    if (_dead || _closing != null) return false;
    final pending = _pending.remove(id);
    if (pending == null) return false;
    final again = pending.id = _nextId++;
    _pending[again] = pending;
    _commands!.send(Call(again, pending.request, pending.chunk?.address));
    return true;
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
    _isolate?.kill(priority: _killPriority);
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
    _isolate?.kill(priority: _killPriority);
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
    _nextAnswer?.complete();
    _nextAnswer = null;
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
    if (_exited) {
      _releaseOrphans();
    } else {
      // Wait for onExit to free the orphans, without keeping this isolate
      // alive for a worker that never exits.
      _port?.keepIsolateAlive = false;
    }
  }

  Smb2Exception _gone(String? path, [Object? cause]) => Smb2Exception(
    'The worker isolate is gone',
    type: Smb2ErrorType.connection,
    path: path,
    cause: cause,
  );

  /// Frees what an abandoned request returned, and calls [then]: once a
  /// pipelined worker has closed the files it opened, at once for a sync one,
  /// which closes them before its next call.
  void _dispose(Object? value, [void Function() then = _noop]) {
    switch (value) {
      case NativeBytes(:final address) when address != 0:
        malloc.free(Pointer<Uint8>.fromAddress(address));
        debugReadBuffersFreed++;
        then();
      case Opened(:final id):
        _closeUnwanted(id, then);
      case (final Opened opened, final NativeBytes bytes):
        _dispose(bytes);
        _closeUnwanted(opened.id, then);
      case (final Opened source, final Opened target):
        _closeUnwanted(source.id, () => _closeUnwanted(target.id, then));
      default:
        then();
    }
  }

  void _closeUnwanted(int id, void Function() then) {
    if (_wake == null || !isUsable) {
      post(CloseHandle(id));
      return then();
    }
    unawaited(
      call(
        CloseHandle(id, wrote: false),
      ).then<void>((_) => then(), onError: (Object _) => then()),
    );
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
  NativeBytes(:final address, :final length) => ownedList(
    Pointer.fromAddress(address),
    length,
  ),
  // An [OpenRead]'s answer.
  (final Opened opened, final NativeBytes bytes) => (
    opened,
    _unwrap(bytes)! as Uint8List,
  ),
  _ => value,
};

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
  /// The id it was sent under, last.
  int id;
  final Request<T> request;
  final String? path;
  final NativeChunk? chunk;
  final Completer<T> completer = Completer<T>();
  void Function()? unregister;

  /// How often [Worker.sendAgain] cut it short.
  int cuts = 0;
  _Pending(this.id, this.request, this.path, this.chunk);

  void complete(Object? value) => completer.complete(value as T);
}

final class _Abandoned {
  final Request<Object?> request;
  final NativeChunk? chunk;
  final Completer<void> ended = Completer();
  _Abandoned(this.request, this.chunk);
}
