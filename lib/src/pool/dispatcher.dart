// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The state of a pool and how a call reaches a worker: the slots, the
/// dispatch, the reconnects and the closes still in flight.
part of 'pool.dart';

/// What every part of [Smb2Pool] works on: its workers and its dispatch.
abstract class _PoolCore {
  _PoolCore(this._slots, this._params, this._board);

  /// The pool itself, which is the one class made of the core and its
  /// mixins: what its handles call back.
  Smb2Pool get _self => this as Smb2Pool;

  final List<Slot> _slots;
  final ConnectParams _params;

  /// The address of what the pipelined workers share about the link
  /// ([LinkBoard]); 0 when they are not pipelined.
  final int _board;
  final Set<Future<void>> _reconnects = {};

  /// The watches in progress.
  final Set<_WatchControl> _watches = {};

  /// The native buffers of the pool's own transfers.
  final ChunkPool _chunks = ChunkPool();

  /// The closes still on their way to the server, and the changes whose
  /// caller gave up and that the server may still make, by path: a call that
  /// would conflict with one waits for it (see [Mutation]).
  final Map<String, Future<void>> _heldPaths = {};

  /// When the pool closed a file last, by path, oldest first, for those of
  /// the last second or so: see [_noteClosed].
  final Map<String, Duration> _closedAt = {};
  final Stopwatch _clock = Stopwatch()..start();

  /// The server's refusal of the last reconnect (credentials, the share),
  /// while it stands: reconnects fail with it at once, without asking the
  /// server, until [_refusalRetry] tries again.
  Smb2Exception? _refusal;
  Timer? _refusalRetry;

  /// The [_tryRefused] under way.
  Future<void>? _tryingRefused;

  /// How many times in a row the share was missing, for the retry's backoff.
  int _shareMissed = 0;

  /// Tries one of the slots with a [Slot.leftOut] again.
  Timer? _leftOutRetry;

  /// The login under way that goes ahead of the others: see [_login].
  Completer<Smb2Exception?>? _firstLogin;

  /// Checks the idle workers' connections, every half of
  /// [ConnectParams.idleCheck]; null when it is off.
  Timer? _idleChecks;

  /// Whether [_PoolCalls.pauseChecks] holds back the checks on a timer and
  /// the retries of the slots that could not reconnect.
  bool _paused = false;

  /// Cancelled on [Smb2Pool.disconnect], to abort the spawns of reconnects.
  final Smb2CancelToken _closing = Smb2CancelToken();
  int _next = 0;

  /// Temporary files of failed uploads and copies that the lost connection
  /// left on the server: see [_removePart].
  final Set<String> _leftovers = {};

  /// The sessions of the connections that were lost, which the server may
  /// still hold, with the files they had open: see [_connect].
  final Set<int> _lostSessions = {};

  /// Set as [Smb2Pool.disconnect] is called: no new call is taken.
  bool _ending = false;

  /// The uploads and copies through a temporary file under way, which
  /// [Smb2Pool.disconnect] leaves the time to remove it.
  final Set<Future<void>> _undoing = {};

  /// Set once the calls made before the disconnect are sent: the workers
  /// are closing.
  bool _closed = false;

  /// The [Smb2Pool.disconnect] in progress or done, for the calls after the first.
  Future<void>? _disconnecting;

  /// Reconnects [slot] when [worker] is lost without a call failing on it:
  /// its isolate died, or a request a caller cancelled hit a network
  /// failure that the requests queued behind it would hit too.
  void _watch(Slot slot, Worker worker) {
    worker.onLost = () {
      if (!_closed) _reconnect(slot, worker).ignore();
    };
    worker.onAbandoned = _holdChange;
  }

  /// Starts the checks of the idle workers' connections: one that has had
  /// nothing to do for [ConnectParams.idleCheck] gets a [Probe], and a
  /// network failure of it reconnects its slot, before a call finds the
  /// connection dead. The buffers of transfers long over go too.
  void _startIdleChecks() {
    final every = _params.idleCheck;
    if (every <= Duration.zero || !Smb2Pool.debugIdleTimer) return;
    _idleChecks = Timer.periodic(every ~/ 2, (_) {
      for (final slot in _slots) {
        if (slot.worker.idleFor >= every) _probe(slot).ignore();
      }
      _chunks.freeUnused();
    });
  }

  /// Stops the idle checks and the retries due, but for that of a login that
  /// the server refused.
  void _stopChecks() {
    _idleChecks?.cancel();
    _idleChecks = null;
    if (_refusal case final refusal? when _isShareMissing(refusal)) {
      _refusalRetry?.cancel();
      _refusalRetry = null;
    }
    for (final slot in _slots) {
      slot.retry?.cancel();
      slot.retry = null;
    }
  }

  /// Brings [slot] back to a live connection, or finds out that it cannot:
  /// an idle worker gets a [Probe], a dead one a reconnect now, instead of
  /// at its next retry. Completes, never with an error, when that is done.
  ///
  /// A reconnect under way may have started while the network was still
  /// down: when it fails on that, one more is tried now. A slot that is
  /// [Slot.leftOut] stays so until its own retry.
  Future<void> _restore(Slot slot) async {
    if (slot.leftOut != null) return;
    final worker = slot.worker;
    final underWay = slot.reconnecting;
    if (underWay == null && worker.isUsable) {
      return slot.probe ??
          (worker.load == 0 ? _probe(slot) : _probeBusy(slot, worker));
    }
    if (underWay != null) {
      final outcome = await underWay;
      if (outcome is! Smb2Exception || _isRefusal(outcome)) return;
      if (_closed) return;
    }
    // Back to the first of the retries' intervals, should it fail again.
    if (slot.reconnecting == null) slot.failures = 0;
    await _reconnect(slot, worker).then<void>((_) {}, onError: (Object _) {});
  }

  /// [_restore] for every slot, once the share is there again.
  Future<void> _restoreAll() async {
    if (_refusal case final refusal? when _isShareMissing(refusal)) {
      await _tryRefused();
    }
    if (_closed) return;
    await Future.wait(_slots.map(_restore));
  }

  /// Checks the line of [worker], which is in the middle of calls, once they
  /// have gone without an answer for as long as a [Probe] waits: a read sent
  /// before the device slept or changed network would otherwise wait for
  /// its whole timeout. The reads are cut short and sent again behind the
  /// echo, on the same connection, which only an echo without an answer
  /// ends: a line that is slow keeps it. Calls that change the share are left
  /// alone.
  Future<void> _probeBusy(Slot slot, Worker worker) async {
    final answers = worker.answers;
    while (true) {
      if (_closed || !worker.isUsable || !identical(slot.worker, worker)) {
        return;
      }
      if (worker.answers != answers || !worker.onlyReads) return;
      // Twice as long each time the same call is cut short: on a line that
      // is only slow it must end, however often the app asks.
      final limit = Duration(seconds: debugProbeSeconds << worker.cuts);
      final left = limit - worker.silentFor;
      if (left <= Duration.zero) break;
      await _pause(left);
    }
    if (slot.probe case final running?) return running;
    // The echo goes ahead of what is sent again.
    if (!_params.pipelined && !worker.sendAgain()) return;
    await _probe(slot, patient: true);
  }

  /// Waits for [time], or until the pool closes.
  Future<void> _pause(Duration time) async {
    final done = Completer<void>();
    void end() {
      if (!done.isCompleted) done.complete();
    }

    final timer = Timer(time, end);
    final unregister = _closing.register(end);
    if (_closed) end();
    await done.future;
    timer.cancel();
    unregister();
  }

  /// Checks [slot]'s line before a call on it: when its worker has been
  /// idle for [ConnectParams.idleCheck] (an app back from the background,
  /// whose line may have died meanwhile), or a [Probe] is on its way
  /// already. A dead line is reconnected first, so the call waits for the
  /// echo's few seconds rather than for its own timeout.
  ///
  /// Null when there is nothing to check: the call then goes on without
  /// yielding, and a write still copies its bytes before the caller's
  /// next statement, a close after it still finds it sent.
  Future<void>? _checkBeforeUse(
    Slot slot,
    Smb2CancelToken? cancelToken,
    String? path,
  ) {
    final every = _params.idleCheck;
    if (slot.probe == null &&
        (every <= Duration.zero || slot.worker.idleFor < every)) {
      return null;
    }
    return _orCancel(_probe(slot), cancelToken, path);
  }

  /// Sends a [Probe] to [slot]'s worker, if it is live and has none on its
  /// way, and reconnects the slot when it finds the connection dead.
  /// Completes, never with an error, once the line has answered or the
  /// slot's reconnect has ended; a probe on its way is shared. See
  /// [Probe.patient].
  Future<void> _probe(Slot slot, {bool patient = false}) {
    final running = slot.probe;
    if (running != null) return running;
    final worker = slot.worker;
    if (_closed || slot.reconnecting != null || !worker.isUsable) {
      return Future.value();
    }
    Smb2Pool.debugProbes++;
    final echo = slot.echo = worker
        .call(Probe(debugProbeSeconds, patient: patient))
        .then<Object?>((_) => null, onError: (Object e) => e);
    final probe = echo.then((e) async {
      if (e is Smb2Exception && e.isNetworkFailure && !_closed) {
        await _reconnect(slot, worker, silent: true).then<void>(
          (_) {},
          onError: (Object why) {
            if (why is Smb2Exception) slot.lost = (worker, why);
          },
        );
      }
    });
    return slot.probe = probe.whenComplete(() {
      slot
        ..probe = null
        ..echo = null;
    });
  }

  /// Number of workers.
  int get workerCount => _slots.length;

  /// Whether [Smb2Pool.disconnect] has been called.
  bool get isClosed => _ending;

  /// The workers, for the concurrency tests' fault injection.
  @internal
  List<Worker> get workersForTest => [for (final s in _slots) s.worker];

  /// The native buffers of the pool's own transfers, for tests.
  @internal
  ChunkPool get chunksForTest => _chunks;

  /// Has the calls that conflict with [path] wait for [end].
  void _holdPath(String path, Future<void> end) {
    final key = pathKey(path);
    final before = _heldPaths[key];
    final pending = before == null
        ? end
        : Future.wait([before, end]).then((_) {});
    _heldPaths[key] = pending;
    unawaited(
      pending.whenComplete(() {
        if (identical(_heldPaths[key], pending)) {
          _heldPaths.remove(key)?.ignore();
        }
      }),
    );
  }

  /// Has the calls that conflict with [change], whose caller gave up, wait
  /// until the worker is done with it at [end], for [_settleLimit] at most:
  /// a later write is not to be undone by an older one.
  void _holdChange(Mutation change, Future<void> end) {
    final bounded = end.timeout(_settleLimit, onTimeout: () {});
    for (final path in change.conflicts) {
      _holdPath(path, bounded);
    }
  }

  /// What is on its way for [key], and with [below] for the paths in the
  /// directory [key] too.
  Iterable<Future<void>> _holdsOf(String key, {required bool below}) sync* {
    for (final MapEntry(key: path, value: end) in _heldPaths.entries) {
      if (path == key || (below && path.startsWith('$key/'))) yield end;
    }
  }

  /// Fails a new call once [Smb2Pool.disconnect] was called.
  void _ensureOpen(String? path) {
    if (_ending) throw _poolClosed(path);
  }

  /// Fails a call that waited while the pool closed.
  void _ensureStillOpen(String? path) {
    if (_closed) throw _poolClosed(path);
  }

  static Smb2Exception _poolClosed(String? path) => Smb2Exception(
    'The pool is closed',
    type: Smb2ErrorType.state,
    path: path,
  );

  /// Whether a worker is connected.
  bool get _anyUsable => _slots.any((s) => s.worker.isUsable);

  /// Whether some slots are interactive workers ([Smb2Pool.connect]'s
  /// `interactiveWorkers`).
  bool get _hasInteractive => _slots.any((s) => s.interactive);

  /// How many slots may serve [request]: every one for an [Interactive]
  /// request, and those that are not interactive workers for the rest.
  int _lanesFor(Request<Object?> request) => request.isInteractive
      ? _slots.length
      : _slots.where((s) => !s.interactive).length;

  /// The least busy slot that is not reconnecting (round robin among
  /// equals), preferring live workers to ones whose reconnect failed; null
  /// when every slot is reconnecting.
  ///
  /// With interactive workers, an [Interactive] [request] takes one of
  /// them, or a less busy slot that is in no transfer; the rest take the
  /// other slots. Any slot will do when none of those is live.
  Slot? _pickNow([Request<Object?>? request]) {
    if (request != null && _hasInteractive) {
      final own = request.isInteractive
          ? _pickAmong((s) => s.interactive || !s.worker.inTransfer)
          : _pickAmong((s) => !s.interactive);
      if (own != null && own.worker.isUsable) return own;
    }
    return _pickAmong((_) => true);
  }

  /// [_pickNow] among the slots that need no check before a call; null
  /// when none serves [request].
  Slot? _pickChecked(Request<Object?> request) {
    final every = _params.idleCheck;
    return _pickAmong(
      (s) =>
          s.probe == null &&
          s.worker.isUsable &&
          (every <= Duration.zero || s.worker.idleFor < every) &&
          (!_hasInteractive ||
              (request.isInteractive
                  ? s.interactive || !s.worker.inTransfer
                  : !s.interactive)),
    );
  }

  Slot? _pickAmong(bool Function(Slot) serves) {
    final start = _next++;
    Slot? best;
    for (var i = 0; i < _slots.length; i++) {
      final slot = _slots[(start + i) % _slots.length];
      if (slot.reconnecting != null || slot.leftOut != null) continue;
      if (!serves(slot)) continue;
      if (best == null || _better(slot, best)) best = slot;
    }
    return best;
  }

  static bool _better(Slot a, Slot b) {
    final aLive = a.worker.isUsable, bLive = b.worker.isUsable;
    if (aLive != bLive) return aLive;
    final byLoad = a.load.compareTo(b.load);
    if (byLoad != 0) return byLoad < 0;
    // Among equals an interactive one, which is only ever compared with
    // the others for a short call: they stay free for the transfers.
    return a.interactive && !b.interactive;
  }

  /// The first slot to finish reconnecting, for [request] as [_pickNow].
  Future<Slot> _pickLater(Request<Object?> request) async {
    while (true) {
      await Future.any([
        for (final s in _slots)
          if (s.leftOut == null) s.reconnecting ?? Future<void>.value(),
      ]).catchError((Object _) {});
      _ensureStillOpen(null);
      final slot = _pickNow(request);
      if (slot != null) return slot;
    }
  }

  /// The least busy of the slots still making their first connection that
  /// is worth waiting for rather than queueing [request] on [live]; null
  /// when none is.
  ///
  /// An open is worth it whenever [live] has something to do, as the file
  /// stays on its worker, and so is a short call behind a transfer. Any
  /// other call is only behind [_worthJoining] more than the joiner has,
  /// and not when the pool is pipelined, where a worker serves many calls
  /// at once.
  Slot? _joinerFor(Request<Object?> request, Slot live) {
    final now =
        request is OpensHandle ||
        request.isInteractive && live.worker.inTransfer;
    if (_params.pipelined && !now) return null;
    final worth = now ? 0 : _worthJoining;
    Slot? best;
    for (final s in _slots) {
      if (!s.joining || s.reconnecting == null) continue;
      if (s.interactive && !request.isInteractive) continue;
      if (s.load + worth >= live.load) continue;
      if (best == null ||
          s.load < best.load ||
          (s.load == best.load && s.interactive)) {
        best = s;
      }
    }
    return best;
  }

  /// The slot for [request] while the pool's workers are still joining it:
  /// [live], or one that joins and takes its share of the calls. Each call
  /// waits for the one it counts on, [_joinWait] at most.
  Future<Slot> _whileJoining(
    Request<Object?> request,
    Slot live,
    Smb2CancelToken? cancelToken,
    String? path,
  ) async {
    var slot = live;
    while (true) {
      final joiner = _joinerFor(request, slot);
      if (joiner == null) return slot;
      joiner.held++;
      try {
        await _orCancel(
          joiner.reconnecting!.timeout(_joinWait, onTimeout: () => joiner),
          cancelToken,
          path,
        );
      } finally {
        joiner.held--;
      }
      _ensureStillOpen(path);
      if (joiner.worker.isUsable) return joiner;
      slot =
          _pickNow(request) ??
          await _orCancel(_pickLater(request), cancelToken, path);
      // Too slow to join, or the server has no room for it.
      if (joiner.joining) return slot;
    }
  }

  /// Runs [request] on the least busy worker, reconnecting and repeating
  /// once after a network failure when [idempotent]. [buffer] makes the
  /// native buffer of a write or a fill, a hold each attempt consumes: a
  /// fill needs a buffer of its own each time, as a worker that died may
  /// still be writing the last one.
  Future<T> _run<T>(
    Request<T> request, {
    NativeChunk Function()? buffer,
    String? path,
    bool idempotent = true,
    bool undoing = false,
    Smb2CancelToken? cancelToken,
  }) => _dispatch<T, T>(
    request,
    _valueOnly,
    buffer: buffer,
    path: path,
    idempotent: idempotent,
    undoing: undoing,
    cancelToken: cancelToken,
  );

  /// Like [_run], returning [result] of the slot that answered and the
  /// value.
  ///
  /// A cancelled [cancelToken] ends the call at once, also while it waits
  /// for a slot or a reconnect. One that is [undoing] a change is still sent
  /// while [Smb2Pool.disconnect] waits for it.
  ///
  /// A change refused because the file is in use is sent again for a moment
  /// when the pool has just closed it: ksmbd answers the close before a read
  /// that was cut short has let go of the file.
  Future<R> _dispatch<T, R>(
    Request<T> request,
    R Function(Slot slot, T value) result, {
    NativeChunk Function()? buffer,
    String? path,
    bool idempotent = true,
    bool undoing = false,
    Smb2CancelToken? cancelToken,
  }) async {
    for (var pause = const Duration(milliseconds: 5); ; pause *= 2) {
      try {
        return await _dispatchOnce(
          request,
          result,
          buffer: buffer,
          path: path,
          idempotent: idempotent,
          undoing: undoing,
          cancelToken: cancelToken,
        );
      } on Smb2Exception catch (e) {
        if (e.ntStatus != 0xC0000043 ||
            pause > _longestLetGo ||
            _closed ||
            request is! Mutation ||
            !_justClosed(request as Mutation)) {
          rethrow;
        }
      }
      await _orCancel(_pause(pause), cancelToken, path);
    }
  }

  /// Whether the pool closed one of the files [change] conflicts with a
  /// moment ago.
  bool _justClosed(Mutation change) {
    final since = _clock.elapsed - _letGo;
    return _closedAt.entries.any(
      (closed) =>
          closed.value > since &&
          change.conflicts
              .map(pathKey)
              .any(
                (key) =>
                    closed.key == key ||
                    (change.coversTree && closed.key.startsWith('$key/')),
              ),
    );
  }

  /// Notes that the file at [path] has just been closed.
  void _noteClosed(String path) {
    final now = _clock.elapsed;
    final key = pathKey(path);
    // The oldest are the first.
    _closedAt
      ..remove(key)
      ..[key] = now;
    while (now - _closedAt.values.first > _letGo) {
      _closedAt.remove(_closedAt.keys.first);
    }
  }

  /// [_dispatch], once.
  Future<R> _dispatchOnce<T, R>(
    Request<T> request,
    R Function(Slot slot, T value) result, {
    NativeChunk Function()? buffer,
    String? path,
    bool idempotent = true,
    bool undoing = false,
    Smb2CancelToken? cancelToken,
  }) async {
    undoing ? _ensureStillOpen(path) : _ensureOpen(path);
    cancelToken?.throwIfCancelled(path: path);
    if (request case final Mutation mutation when _heldPaths.isNotEmpty) {
      // A rename or rmdir of a directory also waits for the files in it:
      // the server refuses one while a file below is open.
      final ends = [
        for (final p in mutation.conflicts)
          ..._holdsOf(pathKey(p), below: mutation.coversTree),
      ];
      if (ends.isNotEmpty) {
        await _orCancel(Future.wait(ends), cancelToken, path);
      }
    }
    Slot slot =
        _pickNow(request) ??
        await _orCancel(_pickLater(request), cancelToken, path);
    if (_joinerFor(request, slot) != null) {
      slot = await _whileJoining(request, slot, cancelToken, path);
    }
    // Each slot at most once: a slot picked again after a check is checked
    // in turn, as another worker's line may have died in the same pause.
    var checked = false;
    for (var tries = 0; tries < _slots.length; tries++) {
      final check = _checkBeforeUse(slot, cancelToken, path);
      if (check == null) break;
      slot.held++;
      try {
        await check;
      } finally {
        slot.held--;
      }
      checked = true;
      _ensureStillOpen(path);
      if (slot.worker.isUsable && slot.reconnecting == null) break;
      // The reconnect failed, or another call's is under way: a live
      // worker may take the call, best one that needs no check.
      slot =
          _pickChecked(request) ??
          _pickNow(request) ??
          await _orCancel(_pickLater(request), cancelToken, path);
    }
    // The check found the line dead and could not reconnect, and no live
    // worker is left: its failure is the call's, without a second wait.
    if (checked) {
      if (slot.lostOnProbe case final why?) throw why;
    }
    final worker = slot.worker;
    // A worker already dead never sends the request: repeating it is safe
    // whatever the call.
    final repeatable = idempotent || !worker.isUsable;
    try {
      return result(
        slot,
        await worker.call(
          request,
          chunk: buffer?.call(),
          cancelToken: cancelToken,
          path: path,
        ),
      );
    } on Smb2Exception catch (e) {
      if (!e.isNetworkFailure || _closed) rethrow;
      Worker fresh;
      try {
        fresh = await _orCancel(_reconnect(slot, worker), cancelToken, path);
      } on Smb2Exception catch (reconnect) {
        if (reconnect.isCancelled || _closed) rethrow;
        if (!repeatable) throw e;
        // The slot cannot reconnect now: repeat on another live worker, or
        // report why the reconnect failed.
        final other = _pickNow(request);
        if (other == null || !other.worker.isUsable) rethrow;
        slot = other;
        fresh = other.worker;
      }
      if (!repeatable) rethrow;
      cancelToken?.throwIfCancelled(path: path);
      return result(
        slot,
        await _again(
          slot,
          fresh,
          fresh.call(
            request,
            chunk: buffer?.call(),
            cancelToken: cancelToken,
            path: path,
          ),
          undoing: undoing,
        ),
      );
    }
  }

  /// [repeat], a call sent again on [worker] after a network failure. When
  /// it fails so too, the slot reconnects at once, though nobody waits for
  /// it: the worker refuses what comes next, the closes of its handles
  /// included, and a file would stay open on a line that still lives. Not
  /// for one that is [undoing] a change: the reconnect would have it tried
  /// again, and so on without end.
  Future<T> _again<T>(
    Slot slot,
    Worker worker,
    Future<T> repeat, {
    bool undoing = false,
  }) async {
    try {
      return await repeat;
    } on Smb2Exception catch (e) {
      if (e.isNetworkFailure && !_closed && !undoing) {
        _reconnect(slot, worker).ignore();
      }
      rethrow;
    }
  }

  /// Runs [request], a [Settled] one, once: a cancelled [cancelToken] skips
  /// it when it has not started, and otherwise waits for its end, for
  /// [_settleLimit] at most, as on a line that answers nothing it would only
  /// come with the timeout. The call then fails as cancelled, and [late] runs
  /// once the request has ended, if the pool is still open.
  Future<T> _settle<T>(
    Request<T> request, {
    required String path,
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken,
    void Function()? late,
    bool undoing = false,
  }) {
    final call = _run<T>(
      request,
      buffer: buffer,
      path: path,
      idempotent: false,
      undoing: undoing,
      cancelToken: cancelToken,
    );
    if (cancelToken == null) return call;
    final settled = Completer<T>();
    Timer? limit;
    final unregister = cancelToken.register(() {
      limit = Timer(_settleLimit, () {
        if (request case final Mutation change) {
          _holdChange(change, call.then((_) {}, onError: (_) {}));
        }
        settled.completeError(cancelToken.cancelledException(path: path));
      });
    });
    // Whether the caller still waits; what is left to do when it does not.
    bool waits() {
      unregister();
      limit?.cancel();
      if (settled.isCompleted && !_ending) late?.call();
      return !settled.isCompleted;
    }

    unawaited(
      call.then<void>(
        (value) {
          if (waits()) settled.complete(value);
        },
        onError: (Object e, StackTrace st) {
          if (!waits()) return;
          e is Smb2Exception && e.isCancelled
              ? settled.completeError(
                  cancelToken.cancelledException(path: path),
                )
              : settled.completeError(e, st);
        },
      ),
    );
    return settled.future;
  }

  /// Runs [request] on [handle]'s worker, reopening the file first when the
  /// worker was replaced, and reconnecting, reopening and repeating once
  /// after a network failure. A handle that reads goes on longer: see
  /// [_resume].
  ///
  /// With nothing to wait for, the request is sent before the caller's
  /// next statement. One that waits for the check of its worker's line
  /// ([_checkBeforeUse]) is still sent before a [Smb2Pool.closeHandle] that
  /// comes meanwhile, which waits for it, as it would be without the
  /// check. [buffer] gives each attempt a buffer, or a hold of one.
  Future<T> _onHandle<T>(
    Smb2PoolHandle handle,
    Request<T> Function(int id) request, {
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken,
  }) async {
    final path = handle.path;
    _ensureOpen(path);
    _ensureHandleOpen(handle);
    cancelToken?.throwIfCancelled(path: path);
    final call = handle.enter();
    try {
      if (handle.writable) {
        return await _sendFirst(
          handle,
          call,
          request,
          buffer,
          cancelToken,
          repeat: true,
        );
      }
      Worker? used;
      try {
        return await _sendFirst(
          handle,
          call,
          request,
          buffer,
          cancelToken,
          using: (worker) => used = worker,
        );
      } on Smb2Exception catch (e) {
        if (!_mayPass(e) || _closed || handle.isClosed) rethrow;
        return await _resume(
          handle,
          call,
          request,
          buffer,
          cancelToken,
          failure: e,
          failed: used,
        );
      }
    } finally {
      handle.leave(call);
    }
  }

  /// Whether a read that failed with [e] may still go on: after a network
  /// failure, or while its worker cannot log on.
  bool _mayPass(Smb2Exception e) =>
      e.isNetworkFailure || identical(e, _refusal);

  /// Goes on with [call], a read of [handle] that ended with [failure] on
  /// [failed], which is lost, or before it was sent when that is null: once
  /// as any call, and then until
  /// [ConnectParams.resumeWithin] has passed since. Each time on its own
  /// slot's new connection, or when that cannot be made on another live
  /// worker, with the file opened again there. A login that the server
  /// refuses ends it, but for a share that is not there yet.
  Future<T> _resume<T>(
    Smb2PoolHandle handle,
    int call,
    Request<T> Function(int id) request,
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken, {
    required Smb2Exception failure,
    required Worker? failed,
  }) async {
    final path = handle.path;
    final since = Stopwatch()..start();
    var last = failure;

    // The worker to replace; null when another call has moved the handle to
    // a live one meanwhile.
    var lost = failed;
    var tries = 0;
    if (failed == null && !handle.slot.worker.isUsable) {
      // It was never sent: its worker could not reconnect just now.
      lost = handle.slot.worker;
      final other = _pickNow(Open(path));
      if (other != null && other.worker.isUsable) {
        handle.moveTo(other);
      } else if (_params.resumeWithin <= Duration.zero) {
        throw failure;
      } else {
        tries = 1;
      }
    }
    var pause = _firstPause;
    var expired = false;
    Never expire() {
      expired = true;
      throw last;
    }

    for (; ; tries++) {
      // The first is not held to the limit, as the repeat of any call.
      final left = tries == 0 ? null : _params.resumeWithin - since.elapsed;
      Future<R> within<R>(Future<R> work) => _orCancel(
        left == null ? work : work.timeout(left, onTimeout: expire),
        cancelToken,
        path,
      );
      try {
        if (tries > 0) {
          if (left! <= pause) expire();
          await _orCancel(_pause(pause), cancelToken, path);
          pause = pause * 2 > _longestPause ? _longestPause : pause * 2;
          if (_refusal case final refusal? when _isShareMissing(refusal)) {
            await within(_tryRefused());
          }
        }
        _ensureStillOpen(path);
        _ensureHandleOpen(handle);
        final slot = handle.slot;
        try {
          if (lost != null) await within(_reconnect(slot, lost));
        } on Smb2Exception catch (e) {
          if (e.isCancelled || _closed) rethrow;
          // Moved already by another read of the handle.
          if (identical(handle.slot, slot)) {
            final other = _pickNow(Open(path));
            if (other == null || !other.worker.isUsable) rethrow;
            handle.moveTo(other);
          }
        }
        for (
          var wait = _beforeSend(handle, call, cancelToken);
          wait != null;
          wait = _beforeSend(handle, call, cancelToken)
        ) {
          lost = handle.slot.worker;
          await within(wait);
        }
        cancelToken?.throwIfCancelled(path: path);
        _ensureHandleOpen(handle);
        final fresh = lost = handle.slot.worker;
        final again = fresh.call(
          request(handle.id),
          chunk: buffer?.call(),
          cancelToken: cancelToken,
          path: path,
        );
        handle.sentNow(call);
        return await _again(handle.slot, fresh, again);
      } on Smb2Exception catch (e) {
        if (expired || _closed || handle.isClosed) rethrow;
        final waits =
            e.isNetworkFailure ||
            (identical(e, _refusal) && _isShareMissing(e));
        if (!waits || since.elapsed >= _params.resumeWithin) rethrow;
        last = e;
      }
    }
  }

  /// Sends [call] on [handle] for the first time, telling [using] the worker
  /// that gets it, or that is asked to open the file again, and with
  /// [repeat] once more after a network failure.
  Future<T> _sendFirst<T>(
    Smb2PoolHandle handle,
    int call,
    Request<T> Function(int id) request,
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken, {
    bool repeat = false,
    void Function(Worker worker)? using,
  }) async {
    final path = handle.path;
    final check = _checkBeforeUse(handle.slot, cancelToken, path);
    // A close that comes while the call waits for the check is sent after
    // it. Not while it waits for a reconnect: the file goes with the old
    // worker, and the call would fail all the same once the handle closed.
    final sent = check != null || handle.waiting.isNotEmpty
        ? handle.started()
        : null;
    final Worker worker;
    final Future<T> first;
    try {
      if (sent != null) {
        handle.slot.held++;
        try {
          if (check != null) await check;
          if (!handle.isTurn(call)) {
            await _orCancel(handle.turn(call), cancelToken, path);
          }
        } finally {
          handle.slot.held--;
        }
        _ensureStillOpen(path);
        if (handle.slot.lostOnProbe case final why?) throw why;
      }
      for (
        var wait = _beforeSend(handle, call, cancelToken);
        wait != null;
        wait = _beforeSend(handle, call, cancelToken)
      ) {
        if (handle.slot.reconnecting == null && handle.isStale) {
          using?.call(handle.slot.worker);
        }
        await wait;
        _ensureStillOpen(path);
        if (sent == null) _ensureHandleOpen(handle);
      }
      worker = handle.slot.worker;
      using?.call(worker);
      first = worker.call(
        request(handle.id),
        chunk: buffer?.call(),
        cancelToken: cancelToken,
        path: path,
      );
      handle.sentNow(call);
    } finally {
      sent?.call();
    }
    try {
      return await first;
    } on Smb2Exception catch (e) {
      if (!repeat || !e.isNetworkFailure) rethrow;
      if (_closed || handle.isClosed) rethrow;
      await _orCancel(_reconnect(handle.slot, worker), cancelToken, path);
      for (
        var wait = _beforeSend(handle, call, cancelToken);
        wait != null;
        wait = _beforeSend(handle, call, cancelToken)
      ) {
        await wait;
      }
      cancelToken?.throwIfCancelled(path: path);
      _ensureHandleOpen(handle);
      final fresh = handle.slot.worker;
      final again = fresh.call(
        request(handle.id),
        chunk: buffer?.call(),
        cancelToken: cancelToken,
        path: path,
      );
      handle.sentNow(call);
      return _again(handle.slot, fresh, again);
    }
  }

  /// What [call] on [handle] waits for before it can be sent, one thing at
  /// a time: the slot's reconnect, the file opened again (once for every
  /// call that needs it), and the calls made before it on the handle, which
  /// a network failure may have sent back to be repeated ([Smb2PoolHandle]
  /// keeps their order). Null when nothing is left.
  Future<void>? _beforeSend(
    Smb2PoolHandle handle,
    int call,
    Smb2CancelToken? cancelToken,
  ) {
    final reconnecting = handle.slot.reconnecting;
    if (reconnecting != null) {
      return _orCancel(reconnecting.then(_workerOf), cancelToken, handle.path);
    }
    // A handle closed meanwhile is not opened again: [_reopen] fails.
    if (handle.isStale) return _reopen(handle, cancelToken);
    if (handle.isTurn(call)) return null;
    return _orCancel(handle.turn(call), cancelToken, handle.path);
  }

  /// Opens [handle]'s file again on its slot's current worker. The open is
  /// shared by every caller that needs it, so it runs without a token;
  /// each caller's [cancelToken] ends only that caller's wait.
  Future<void> _reopen(Smb2PoolHandle handle, Smb2CancelToken? cancelToken) {
    _ensureHandleOpen(handle);
    return _orCancel(
      handle.reopen(
        (worker) => worker.call<Opened>(
          handle.writable
              // Never emptied or made again: the data written so far must
              // be there.
              ? OpenWrite(
                  handle.path,
                  truncate: false,
                  temporary: handle.temporary,
                  create: false,
                )
              : Open(handle.path, shareDelete: handle.shareDelete),
          path: handle.path,
        ),
      ),
      cancelToken,
      handle.path,
    );
  }

  /// Fails when [handle] was closed, or could not be opened again, while
  /// the call waited for its reopen: its id would name another file.
  void _ensureCurrent(Smb2PoolHandle handle) {
    _ensureHandleOpen(handle);
    if (handle.isStale) {
      throw Smb2Exception(
        'The handle could not be opened again after a reconnect',
        type: Smb2ErrorType.state,
        path: handle.path,
      );
    }
  }

  void _ensureHandleOpen(Smb2PoolHandle handle) {
    if (handle.isClosed) {
      throw Smb2Exception(
        'The handle is closed',
        type: Smb2ErrorType.state,
        path: handle.path,
      );
    }
  }

  /// Replaces [failed], the worker of [slot], with a new connection — once
  /// for any number of callers that saw it fail. [silent] when a [Probe]
  /// got no answer: see [_replace].
  /// [afterRefusal] for the one that finds out whether a refusal still
  /// stands ([_refuse]).
  Future<Worker> _reconnect(
    Slot slot,
    Worker failed, {
    bool silent = false,
    bool afterRefusal = false,
  }) {
    if (!identical(slot.worker, failed)) return Future.value(slot.worker);
    final existing = slot.reconnecting;
    if (existing != null) return existing.then(_workerOf);
    if (slot.leftOut case final why? when !afterRefusal) {
      return Future.error(why);
    }
    // Paused, nothing else finds out that the share is back.
    final refusal = _refusal;
    if (refusal != null &&
        !afterRefusal &&
        !(_paused && _isShareMissing(refusal))) {
      return Future.error(refusal);
    }
    slot
      ..joining = !slot.tried
      ..tried = true;
    slot.retry?.cancel();
    slot.retry = null;
    final future = slot.reconnecting = _replace(
      slot,
      failed,
      silent: silent,
    ).then<Object>((worker) => worker, onError: (Object e) => e);
    // A line that drops may not drop alone (the server restarted, the
    // network changed): the idle workers are checked at once.
    if (slot.failures == 0 && slot.joined) {
      for (final other in _slots) {
        if (!identical(other, slot) && other.worker.load == 0) {
          _probe(other).ignore();
        }
      }
    }
    final done = future.then<void>((outcome) {
      // First, for the callers told of the outcome next.
      if (identical(slot.reconnecting, future)) slot.reconnecting = null;
      slot.joining = false;
      if (outcome is Worker) {
        slot
          ..failures = 0
          ..leftOut = null;
        _shareIsBack();
        _removeLeftovers();
      } else if (outcome is Smb2Exception &&
          !slot.joined &&
          _isRefusal(outcome) &&
          !_isShareMissing(outcome)) {
        _leaveOut(slot, outcome);
      } else if (outcome is Smb2Exception && _isRefusal(outcome)) {
        _refuse(outcome);
      } else {
        slot.leftOut = null;
        _scheduleRetry(slot);
      }
    });
    _reconnects.add(done);
    done.whenComplete(() => _reconnects.remove(done)).ignore();
    return future.then(_workerOf);
  }

  Future<Worker> _replace(
    Slot slot,
    Worker failed, {
    required bool silent,
  }) async {
    // A line that left an echo unanswered would leave the logoff so too,
    // for 5 seconds more. With a request in flight the logoff stays: on a
    // line that is only slow, it is what makes sure that a write sent
    // before does not land after those of the new connection.
    // A call interrupted since the last reply counts as one in flight; reads
    // leave nothing to land.
    await failed.close(
      logoff: !silent || !failed.onlyReads || failed.interrupted,
    );
    _ensureStillOpen(null);
    if (failed.session != 0) _lostSessions.add(failed.session);
    final worker = await _login(slot, failed.session);
    _watch(slot, worker);
    if (_closed) {
      await worker.close();
      _ensureStillOpen(null);
    }
    slot
      ..worker = worker
      ..joined = true;
    return worker;
  }

  /// Connects a worker. When several lines dropped together one login goes
  /// first, and the others follow once the server has taken it, or fail
  /// with its refusal: a password changed meanwhile costs one bad login,
  /// not one for each worker. They wait [_firstLoginWait] at most, as a
  /// server that does not answer refuses nothing. [lost] is the session of
  /// the worker it takes the place of. The first login of a slot does not
  /// wait: that of the pool's first worker went ahead of it.
  ///
  /// What a slot that never joined is refused is not the pool's, unless it is
  /// the password: a server with no room for one more still takes back a
  /// line it had.
  Future<Worker> _login(Slot slot, int lost) async {
    if (slot.joining) return _connect(slot, lost);
    for (var first = _firstLogin; first != null; first = _firstLogin) {
      final why = await first.future.timeout(
        _firstLoginWait,
        onTimeout: () => null,
      );
      _ensureStillOpen(null);
      if (_refusal case final refusal?) throw refusal;
      if (why == null) return _connect(slot, lost);
      if (!slot.joined) throw why;
    }
    final mine = _firstLogin = Completer<Smb2Exception?>();
    Smb2Exception? why;
    try {
      return await _connect(slot, lost);
    } on Smb2Exception catch (e) {
      if (_isRefusal(e) && !_closed) {
        why = e;
        if (slot.joined || e.type == Smb2ErrorType.auth) _refuse(e);
      }
      rethrow;
    } finally {
      _firstLogin = null;
      mine.complete(why);
    }
  }

  /// Spawns a worker for [slot] that has the server close the session
  /// [lost], should it still hold it: its files are free at once, and
  /// nothing sent on the lost line lands after what the new one sends.
  ///
  /// A server that has restarted may give the ids of the old sessions out
  /// again (ksmbd counts from 1), so that [lost] would name a session in
  /// use. It is not named when a live worker has it, nor when it is as small
  /// as a count, since it may be another client's then; and once a login
  /// gets the id of a session that was lost, no id from before it is.
  Future<Worker> _connect(Slot slot, int lost) async {
    final free =
        lost.toUnsigned(64) >> 16 != 0 &&
        _slots.every((s) => !s.worker.isUsable || s.worker.session != lost);
    final worker = await Worker.spawn(
      _params,
      abort: _closing,
      previousSession: free && _lostSessions.contains(lost) ? lost : 0,
      board: _board,
      line: _slots.indexOf(slot),
    );
    if (_lostSessions.contains(worker.session)) {
      _lostSessions.clear();
      for (final slot in _slots) {
        slot.worker.session = 0;
      }
    }
    _lostSessions.remove(lost);
    return worker;
  }

  /// Removes [part], the temporary file of a failed upload or copy. With no
  /// connection to do it on, or while another client has it open, the next
  /// reconnect does.
  Future<void> _removePart(String part) async {
    try {
      await _run<void>(DeleteFile(part), path: part, undoing: true);
    } on Smb2Exception catch (e) {
      if (!_ending && (e.isTransient || _refusal != null)) {
        _leftovers.add(part);
      }
    }
  }

  /// Runs [change], which goes through temporary files that it removes when
  /// it fails, and has [Smb2Pool.disconnect] wait for them.
  Future<T> _undoable<T>(Future<T> Function() change) {
    final done = Completer<void>();
    _undoing.add(done.future);
    return change().whenComplete(() {
      _undoing.remove(done.future);
      done.complete();
    });
  }

  /// Waits for [removal], the clean-up after [error]; after a cancellation
  /// for [_settleLimit] at most, and it goes on alone.
  Future<void> _cleanedUp(Future<void> removal, Object error) =>
      error is Smb2Exception && error.isCancelled
      ? removal.timeout(_settleLimit, onTimeout: () {})
      : removal;

  /// Removes the [_leftovers], now that a worker is connected.
  void _removeLeftovers() {
    if (_ending || _leftovers.isEmpty) return;
    final parts = _leftovers.toList();
    _leftovers.clear();
    for (final part in parts) {
      _removePart(part).ignore();
    }
  }

  /// Tries [slot]'s reconnect again in the background after a network
  /// failure, 1, 2, 4, ... up to 32 seconds apart, until it succeeds or the
  /// pool closes.
  void _scheduleRetry(Slot slot) {
    if (_ending || _paused) return;
    final delay = Duration(seconds: 1 << min(slot.failures++, 5));
    slot.retry?.cancel();
    slot.retry = Timer(delay, () {
      slot.retry = null;
      if (_closed || slot.worker.isUsable || slot.reconnecting != null) return;
      _reconnect(slot, slot.worker).ignore();
    });
  }

  /// Whether a reconnect that failed with [e] was refused, and would be
  /// again: not when the server, or this machine, was only short of
  /// something for the moment. A failure of an unknown type counts as a
  /// refusal: it may be a login, and those are not tried in a row.
  static bool _isRefusal(Smb2Exception e) => !e.isTransient;

  /// Whether [e] is a share that is not there, on a server that took the
  /// login: one that starts brings its shares up after the network, and an
  /// attempt costs the account nothing.
  static bool _isShareMissing(Smb2Exception e) => e.ntStatus == 0xC00000CC;

  /// Holds [refusal] for every reconnect of the pool, and tries one slot
  /// again after [Smb2Pool.debugRefusedRetry], or for a share that is
  /// missing after 1, 2, 4, ... up to 32 seconds; when it connects, the
  /// other dead slots follow. One login attempt per interval, however many
  /// workers and calls, so retries do not lock an account out.
  void _refuse(Smb2Exception refusal) {
    final before = _refusal;
    _refusal = refusal;
    if (_ending) return;
    final missing = _isShareMissing(refusal);
    if (_refusalRetry != null) {
      // The login itself is refused now: the short interval is not for it.
      if (missing || before == null || !_isShareMissing(before)) return;
      _refusalRetry!.cancel();
      _refusalRetry = null;
    }
    if (missing && _paused) return;
    final after = missing
        ? Duration(seconds: 1 << min(_shareMissed++, 5))
        : Smb2Pool.debugRefusedRetry;
    _refusalRetry = Timer(after, () => _tryRefused().ignore());
  }

  /// Tries one of the slots that a refusal holds back, now. Completes, never
  /// with an error, once it has connected or not; one under way is shared.
  Future<void> _tryRefused() =>
      _tryingRefused ??= _tryOneRefused().whenComplete(() {
        _tryingRefused = null;
      });

  Future<void> _tryOneRefused() async {
    _refusalRetry?.cancel();
    _refusalRetry = null;
    if (_closed) return;
    final dead = [
      for (final s in _slots)
        if (!s.worker.isUsable && s.reconnecting == null && s.leftOut == null)
          s,
    ];
    if (dead.isEmpty) {
      _refusal = null;
      return;
    }
    try {
      // The refusal stands for every other call until this login ends.
      await _reconnect(dead.first, dead.first.worker, afterRefusal: true);
    } on Smb2Exception catch (e) {
      if (_isRefusal(e)) {
        // Refused again: the next try is set here, as a slot that never
        // joined does not do it for the pool.
        _refuse(e);
        return;
      }
      // Nothing says that the server still refuses: back to the retries.
      _refusal = null;
      dead.skip(1).forEach(_scheduleRetry);
      return;
    }
    _refusal = null;
    _reconnectDead();
  }

  /// Reconnects every slot that has no worker and is not at it already.
  void _reconnectDead() {
    if (_closed) return;
    for (final s in _slots) {
      if (s.worker.isUsable || s.reconnecting != null) continue;
      _reconnect(s, s.worker).ignore();
    }
  }

  /// A worker connected: the share is there, for the other slots too.
  void _shareIsBack() {
    _shareMissed = 0;
    final refusal = _refusal;
    if (refusal == null || !_isShareMissing(refusal)) return;
    _refusal = null;
    _refusalRetry?.cancel();
    _refusalRetry = null;
    _reconnectDead();
  }

  /// Goes on without [slot], whose first login the server refused with
  /// [why] after it took another with the same credentials: a limit on the
  /// connections, most likely. One of the slots left out is tried again every
  /// [Smb2Pool.debugRefusedRetry], and the others follow when it connects.
  void _leaveOut(Slot slot, Smb2Exception why) {
    slot.leftOut = why;
    if (_ending || _leftOutRetry != null) return;
    _leftOutRetry = Timer(Smb2Pool.debugRefusedRetry, () async {
      _leftOutRetry = null;
      if (_closed) return;
      final out = [
        for (final s in _slots)
          if (s.leftOut != null) s,
      ];
      if (out.isEmpty) return;
      final first = out.first;
      final why = first.leftOut!;
      if (_refusal != null) return _leaveOut(first, why);
      try {
        await _reconnect(first, first.worker, afterRefusal: true);
      } on Smb2Exception catch (_) {
        // Refused again; or after a network failure the slot has the
        // retries of any other, and the rest wait here.
        for (final s in out) {
          if (s.leftOut case final why?) return _leaveOut(s, why);
        }
        return;
      }
      for (final s in out.skip(1)) {
        _reconnect(s, s.worker, afterRefusal: true).ignore();
      }
    });
  }

  /// Connects the pool's first worker, alone: a wrong password costs one bad
  /// login. The others join behind it: see [_joinOthers].
  Future<void> _connectFirst(Slot slot, Smb2CancelToken? cancelToken) async {
    final Worker worker;
    try {
      worker = await Worker.spawn(
        _params,
        abort: cancelToken,
        board: _board,
        line: _slots.indexOf(slot),
      );
    } catch (e) {
      cancelToken?.throwIfCancelled();
      if (e is Smb2Exception) rethrow;
      throw Smb2Exception('Cannot start a worker: $e', cause: e);
    }
    if (cancelToken != null && cancelToken.isCancelled) {
      await worker.close();
      throw cancelToken.cancelledException();
    }
    slot
      ..worker = worker
      ..tried = true
      ..joined = true;
    _watch(slot, worker);
  }

  /// Connects the slots that have no worker yet, all together, and does not
  /// wait for them.
  void _joinOthers() {
    for (final slot in _slots) {
      if (!slot.joined) _reconnect(slot, slot.worker).ignore();
    }
  }

  /// Completes once every worker has joined the pool, or could not. For
  /// tests and measurements.
  @internal
  Future<void> get joinedForTest async {
    while (_slots.any((s) => s.joining)) {
      await Future.wait([
        for (final s in _slots)
          if (s.joining) ?s.reconnecting,
      ]);
      await Future<void>.delayed(Duration.zero);
    }
  }
}

/// [future], or the cancellation of [token] if that comes first. The work
/// behind [future] goes on; its outcome is dropped.
///
/// It takes as many turns with a [token] as without: calls that wait for
/// the same [future] go on in the order they were made.
Future<T> _orCancel<T>(Future<T> future, Smb2CancelToken? token, String? path) {
  if (token != null && token.isCancelled) {
    future.ignore();
    return Future.error(token.cancelledException(path: path));
  }
  final completer = Completer<T>();
  final unregister =
      token?.register(() {
        if (!completer.isCompleted) {
          completer.completeError(token.cancelledException(path: path));
        }
      }) ??
      _noop;
  unawaited(
    future.then(
      (value) {
        unregister();
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object e, StackTrace st) {
        unregister();
        if (!completer.isCompleted) completer.completeError(e, st);
      },
    ),
  );
  return completer.future;
}

T _valueOnly<T>(Slot _, T value) => value;

/// The worker of a reconnect that ended with [outcome], or its failure
/// thrown. The future shared by the callers holds the failure as a value
/// ([Slot.reconnecting]): an error does not cross from the zone it was made
/// in to a caller's error zone (runZonedGuarded), which would wait for ever.
Worker _workerOf(Object outcome) => outcome is Worker
    ? outcome
    : Error.throwWithStackTrace(outcome, StackTrace.current);

/// How long a cancelled call waits for a change of the share under way: as
/// long as a [Probe] for its echo.
const Duration _settleLimit = Duration(seconds: 5);

/// How long a disconnect waits for the uploads and copies it cuts short to
/// remove their temporary files.
const Duration _undoLimit = Duration(seconds: 3);

/// How long a call waits for a worker that is about to join the pool.
const Duration _joinWait = Duration(seconds: 2);

/// How many more calls than a worker about to join a live one has before the
/// next call waits for the other: a login takes as long as about five short
/// calls.
const int _worthJoining = 5;

/// How long a read waits before it tries again after a network failure: the
/// first time, and at most.
const Duration _firstPause = Duration(milliseconds: 250);
const Duration _longestPause = Duration(seconds: 1);

/// How long after the close of a file a change to it may find it still in
/// use for the pool's sake, and the longest pause before it is sent again.
const Duration _letGo = Duration(seconds: 1);
const Duration _longestLetGo = Duration(milliseconds: 160);

/// How long a login waits for the one ahead of it.
const Duration _firstLoginWait = Duration(seconds: 3);
