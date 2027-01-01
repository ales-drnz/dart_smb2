// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The state of a pool and how a call reaches a worker: the slots, the
/// dispatch, the checks of idle lines and the closes still in flight.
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

  /// The calls whose caller gave up and whose file the server may still have
  /// open: see [_LeftOpen].
  final List<_LeftOpen> _leftOpen = [];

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

  /// The login under way that goes ahead of the others: see
  /// [_PoolLogins._login].
  Completer<Smb2Exception?>? _firstLogin;

  /// Checks the idle workers' connections, every half of
  /// [ConnectParams.idleCheck]; null when it is off.
  Timer? _idleChecks;

  /// Whether [_PoolCalls.pauseChecks] holds back the checks on a timer and
  /// the retries of the slots that could not reconnect.
  bool _paused = false;

  /// The calls under way but for the writes of a [Smb2Pool.streamWrite] and
  /// the opens for writing, how many of them have started, and when one
  /// started or ended last: see [_sharedSince].
  int _callsUnderWay = 0;
  int _callsStarted = 0;
  Duration _lastCall = Duration.zero;

  /// Whether the pool serves other calls next to a [Smb2Pool.streamWrite]
  /// that began when [_callsStarted] was [started]: one is under way, or was
  /// a moment ago and the next may follow.
  bool _sharedSince(int started) =>
      _callsStarted != started &&
      (_callsUnderWay > 0 || _clock.elapsed - _lastCall < _nextCall);

  /// Runs [call], which counts for [_sharedSince].
  Future<T> _counted<T>(Future<T> Function() call) async {
    _callsUnderWay++;
    _callsStarted++;
    try {
      return await call();
    } finally {
      _callsUnderWay--;
      _lastCall = _clock.elapsed;
    }
  }

  /// Cancelled on [Smb2Pool.disconnect], to abort the spawns of reconnects.
  final Smb2CancelToken _closing = Smb2CancelToken();
  int _next = 0;

  /// Temporary files of failed uploads and copies that the lost connection
  /// left on the server: see [_removePart].
  final Set<String> _leftovers = {};

  /// The sessions of the connections that were lost, which the server may
  /// still hold, with the files they had open: see [_PoolLogins._connect].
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

  /// Replaces [failed], the worker of [slot], with a new connection, once
  /// for any number of callers that saw it fail. [silent] when a [Probe]
  /// got no answer: see [_PoolLogins._replace].
  Future<Worker> _reconnect(Slot slot, Worker failed, {bool silent = false});

  /// Tries one of the slots that a refusal holds back, now. Completes, never
  /// with an error, once it has connected or not; one under way is shared.
  Future<void> _tryRefused();

  /// Reconnects [slot] when [worker] is lost without a call failing on it:
  /// its isolate died, or a request a caller cancelled hit a network
  /// failure that the requests queued behind it would hit too.
  void _watch(Slot slot, Worker worker) {
    worker.onLost = () {
      if (!_closed) _reconnect(slot, worker).ignore();
    };
    worker.onAbandoned = (request, ended) {
      if (request.opens case final path?) {
        _leftOpen
          ..removeWhere((left) => left.isOver)
          ..add(_LeftOpen(this, slot, worker, path, ended));
        if (!_params.pipelined) _echoAfter(slot, worker, ended).ignore();
      }
      if (request case final Mutation change) _holdChange(change, ended);
    };
  }

  /// Has a sync [worker] close the file that a call cut short may have left
  /// open, when it gets no call that does: it reads the reply to the open
  /// with its next one, and other clients find the file in use till then. An
  /// echo is enough. It waits [_restAfterCancel], as most cancelled calls have
  /// another behind them, which would wait for the echo.
  Future<void> _echoAfter(Slot slot, Worker worker, Future<void> ended) async {
    await ended;
    final completed = worker.completed;
    await _pause(_restAfterCancel);
    if (worker.load > 0 ||
        worker.completed != completed ||
        !identical(slot.worker, worker)) {
      return;
    }
    await _probe(slot);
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
      // Closes are not worth a wait: the echo tells as soon as they would.
      final limit = worker.onlyCloses
          ? Duration.zero
          : Duration(seconds: debugProbeSeconds << worker.cuts);
      final left = limit - worker.silentFor;
      if (left <= Duration.zero) break;
      await _pause(left, unless: worker.nextAnswer);
    }
    if (slot.probe case final running?) return running;
    // The echo goes ahead of what is sent again.
    if (!_params.pipelined && !worker.sendAgain()) return;
    await _probe(slot, patient: true);
  }

  /// Waits for [time], or until the pool closes or [unless] completes.
  Future<void> _pause(Duration time, {Future<void>? unless}) async {
    final done = Completer<void>();
    void end() {
      if (!done.isCompleted) done.complete();
    }

    final timer = Timer(time, end);
    final unregister = _closing.register(end);
    if (_closed) end();
    unless?.whenComplete(end).ignore();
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

  /// The handles not closed yet on each slot, for tests.
  @internal
  List<int> get filesForTest => [for (final s in _slots) s.files];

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
    bool about(String path) =>
        path == key || (below && path.startsWith('$key/'));
    for (final MapEntry(key: path, value: end) in _heldPaths.entries) {
      if (about(path)) yield end;
    }
    for (final left in _leftOpen) {
      if (about(left.key)) yield left.closed;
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

  /// The least busy slot that is not reconnecting (among equals, round
  /// robin, or see [_hasReadiest]), preferring live workers to ones whose
  /// reconnect failed; null when every slot is reconnecting.
  ///
  /// With interactive workers, an [Interactive] [request] takes one of
  /// them, or a less busy slot that is in no transfer; the rest take the
  /// other slots. Any slot will do when none of those is live.
  Slot? _pickNow([Request<Object?>? request]) {
    if (request != null && _hasInteractive) {
      final own = request.isInteractive
          ? _pickAmong(request, (s) => s.interactive || !s.worker.inTransfer)
          : _pickAmong(request, (s) => !s.interactive);
      if (own != null && own.worker.isUsable) return own;
    }
    return _pickAmong(request, (_) => true);
  }

  /// [_pickNow] among the slots that need no check before a call; null
  /// when none serves [request].
  Slot? _pickChecked(Request<Object?> request) {
    final every = _params.idleCheck;
    return _pickAmong(
      request,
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

  Slot? _pickAmong(Request<Object?>? request, bool Function(Slot) serves) {
    final start = _next++;
    Slot? best;
    for (var i = 0; i < _slots.length; i++) {
      final slot = _slots[(start + i) % _slots.length];
      if (slot.reconnecting != null || slot.leftOut != null) continue;
      if (!serves(slot)) continue;
      if (best == null || _better(slot, best, request)) best = slot;
    }
    if (best == null || !_hasReadiest(best, request)) return best;
    // Not one with a file open, whose next read would wait behind the call.
    final equals = [
      for (final slot in _slots)
        if (slot.reconnecting == null &&
            slot.leftOut == null &&
            serves(slot) &&
            slot.worker.isUsable &&
            slot.load == 0 &&
            slot.interactive == best.interactive &&
            slot.files == best.files)
          slot,
    ];
    // The one used last: after a rest of some 200 ms the TCP of the server
    // starts again from a few packets, and a reply longer than those takes
    // more round trips.
    final ready = equals.reduce(
      (a, b) => b.worker.lastData.isAfter(a.worker.lastData) ? b : a,
    );
    // On a line that loses packets a connection sends less after each loss,
    // and long reads that all went to one would be slower than on several.
    if (ready.worker.endedLong) return best;
    // A large listing warms its connection, and the covers of the folder take
    // them all: behind one the reads go around, so that each has its turn.
    if (ready.worker.endedListing && !_lists(request)) return best;
    // A file stays where it is opened, and its reads may be long. Behind a
    // rest the opens go around: a stream would fill the link sooner on a
    // connection that is still half warm, and the calls next to it would
    // wait longer. Those one after the other keep theirs.
    return request is OpensHandle && ready.worker.hasRested ? best : ready;
  }

  static bool _lists(Request<Object?>? request) =>
      request is ListDirectory || request is ListDirectoryIds;

  /// Whether [best] is not taken by turns but for its connection, among the
  /// pipelined workers with nothing to do ([_pickAmong]). A sync worker is held by each call and
  /// by the close after it, so there the calls keep going around. So do the
  /// writes everywhere: on a line that loses packets a connection sends less
  /// after each loss, and one that carried them all would be the slowest.
  bool _hasReadiest(Slot best, Request<Object?>? request) =>
      _params.pipelined &&
      best.load == 0 &&
      best.worker.isUsable &&
      request is! Echo &&
      request is! Write &&
      request is! OpenWrite;

  bool _better(Slot a, Slot b, Request<Object?>? request) {
    final aLive = a.worker.isUsable, bLive = b.worker.isUsable;
    if (aLive != bLive) return aLive;
    final byLoad = a.load.compareTo(b.load);
    if (byLoad != 0) return byLoad < 0;
    // Among equals an interactive one, which is only ever compared with
    // the others for a short call: they stay free for the transfers.
    if (a.interactive != b.interactive) return a.interactive;
    if (!_params.pipelined || a.load != 0) return false;
    // An echo is there to keep a connection alive: the one that needs it.
    if (request is Echo) return a.worker.idleFor > b.worker.idleFor;
    if (a.files != b.files) return a.files < b.files;
    // The writes go around by themselves, whatever calls come between them.
    // For the others see [_hasReadiest].
    return (request is Write || request is OpenWrite) &&
        a.worker.idleFor > b.worker.idleFor;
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
  }) {
    Future<R> send() => _dispatchUntilFree(
      request,
      result,
      buffer: buffer,
      path: path,
      idempotent: idempotent,
      undoing: undoing,
      cancelToken: cancelToken,
    );
    return request is OpenWrite ? send() : _counted(send);
  }

  Future<R> _dispatchUntilFree<T, R>(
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
        // A rename over a file that is open is refused as ACCESS_DENIED.
        final inUse = switch (request) {
          Rename(overwrite: true) when e.ntStatus == 0xC0000022 => true,
          _ => e.ntStatus == 0xC0000043,
        };
        if (!inUse ||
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
    if (request case final Mutation mutation
        when _heldPaths.isNotEmpty || _leftOpen.isNotEmpty) {
      _leftOpen.removeWhere((left) => left.isOver);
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
  /// check. [buffer] gives each attempt a buffer, or a hold of one. [counts]
  /// as in [_counted].
  Future<T> _onHandle<T>(
    Smb2PoolHandle handle,
    Request<T> Function(int id) request, {
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken,
    bool counts = true,
  }) {
    Future<T> send() => _onHandleNow(handle, request, buffer, cancelToken);
    return counts ? _counted(send) : send();
  }

  Future<T> _onHandleNow<T>(
    Smb2PoolHandle handle,
    Request<T> Function(int id) request,
    NativeChunk Function()? buffer,
    Smb2CancelToken? cancelToken,
  ) async {
    final path = handle.path;
    _ensureOpen(path);
    // First: a transfer that is cancelled closes its file.
    cancelToken?.throwIfCancelled(path: path);
    _ensureHandleOpen(handle);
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
  /// until [_settleLimit] from it at most, and it goes on alone.
  Future<void> _cleanedUp(
    Future<void> removal,
    Object error,
    Smb2CancelToken? cancelToken,
  ) {
    if (error is! Smb2Exception || !error.isCancelled) return removal;
    final left = _settleLimit - (cancelToken?.cancelledFor ?? Duration.zero);
    return removal.timeout(
      left.isNegative ? Duration.zero : left,
      onTimeout: () {},
    );
  }

  /// Removes the [_leftovers], now that a worker is connected.
  void _removeLeftovers() {
    if (_ending || _leftovers.isEmpty) return;
    final parts = _leftovers.toList();
    _leftovers.clear();
    for (final part in parts) {
      _removePart(part).ignore();
    }
  }
}

/// A call that opened a path and whose caller gave up. A pipelined worker is done with it
/// once the file is closed. A sync one that was cut short in the middle of the
/// open has not read the reply: it does with its next call, and sends the
/// close, which the server has answered by the end of the one after.
final class _LeftOpen {
  final _PoolCore _pool;
  final Slot _slot;
  final Worker _worker;
  final String _path;

  /// The [pathKey] of the file.
  final String key;

  final Future<void> _ended;

  /// [Worker.completed] as the worker was done with the read; null before.
  int? _mark;

  _LeftOpen(this._pool, this._slot, this._worker, this._path, this._ended)
    : key = pathKey(_path) {
    unawaited(
      _ended.then((_) {
        _mark = _worker.completed;
        _pool._noteClosed(_path);
      }),
    );
  }

  /// Whether the file is closed, or the worker is gone.
  bool get isOver => switch (_mark) {
    null => false,
    final mark =>
      _pool._params.pipelined ||
          _worker.completed >= mark + 2 ||
          !_worker.isUsable,
  };

  /// Completes once [isOver], for a change that conflicts with the file:
  /// after [_settleLimit] at most. A worker with nothing to do gets echoes.
  late final Future<void> closed = _close().timeout(
    _settleLimit,
    onTimeout: () {},
  );

  Future<void> _close() async {
    await _ended;
    for (var echoes = 0; !isOver && echoes < 2;) {
      if (_worker.load > 0) {
        await _worker.nextAnswer;
      } else {
        echoes++;
        await _pool._probe(_slot);
      }
    }
    // An echo may be answered before the close of a file still being read.
    _pool._noteClosed(_path);
  }
}

/// How long after a call of the pool the next may still follow it, as when
/// an app lists one directory after the other.
const Duration _nextCall = Duration(seconds: 1);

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

/// How long a worker has nothing to do after a cancelled call that opens a file
/// before it gets an echo.
const Duration _restAfterCancel = Duration(milliseconds: 200);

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
