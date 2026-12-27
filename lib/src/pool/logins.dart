// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// How the workers of a pool connect: the first login and the others, the
/// reconnects, their retries and the logins the server refuses.
part of 'pool.dart';

/// The logins of [Smb2Pool].
mixin _PoolLogins on _PoolCore {
  /// [afterRefusal] for the reconnect that finds out whether a refusal still
  /// stands ([_refuse]).
  @override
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

  @override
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

/// Whether a reconnect that failed with [e] was refused, and would be
/// again: not when the server, or this machine, was only short of
/// something for the moment. A failure of an unknown type counts as a
/// refusal: it may be a login, and those are not tried in a row.
bool _isRefusal(Smb2Exception e) => !e.isTransient;

/// Whether [e] is a share that is not there, on a server that took the
/// login: one that starts brings its shares up after the network, and an
/// attempt costs the account nothing.
bool _isShareMissing(Smb2Exception e) => e.ntStatus == 0xC00000CC;

/// How long a login waits for the one ahead of it.
const Duration _firstLoginWait = Duration(seconds: 3);
