// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The async side of a pipelined worker: reads and writes, large whole files
/// among them, split into parts kept in flight within a window; listings,
/// opens for reading, closes, small whole files, batches, stats, statvfs and
/// echoes sent at once; and the event loop that completes them between the
/// worker's messages.
part of 'worker_main.dart';

/// Serves a pipelined worker's reads and writes through a handle, and the
/// other requests that [serve] names, with libsmb2's async calls, so a stat
/// does not wait for a whole chunk of a stream, nor for a listing or an
/// open; every other request stays sync, and its wait serves the async ones
/// too. The worker
/// answers a call only once libsmb2 can no longer touch its buffers: after
/// the callback of its last request, or once the connection is closed
/// under them ([_break]).
///
/// A read is split into sub-reads of [LaneWindow.room] bytes at most
/// (the server's MaxReadSize caps it), which go out in the order the reads
/// came, with no more bytes in flight on the connection than the worker's
/// part of the pool's window: the replies a stat's waits behind. The window
/// follows the link, as the echoes sent behind the transfers find it
/// ([LinkBoard]). libsmb2 may answer a sub-read short, sizing it to
/// the credits it holds; the rest is asked again, and a sub-read that comes
/// back empty marks the end of the file. The read answers with the bytes
/// up to it, in one buffer, as a sync read would. A [WriteHandle] is split
/// into sub-writes the same way, within a window of its own, and answers
/// once the server has taken every byte.
///
/// The other requests go out at once, [pipelineMaxOps] at most; the next
/// ones wait their turn, in order. The bytes of a whole file or of a range
/// that its first request does not bring are read through a handle, in
/// sub-reads as any other. What a request cannot finish (a link the compound
/// stops on, the rest of a short range) goes on sync, run outside libsmb2's
/// callbacks ([_ready]): a callback must not make a sync call.
///
/// The calls on a handle keep their order where it matters ([_HandleIo]):
/// a [CloseHandle], [FsyncHandle] or [FtruncateHandle] runs once the reads
/// and writes sent before it are back, as a reply writes to the handle, and
/// those after it wait for it; a write waits for one of the same range. A
/// call on a path waits for the writes sent to it ([_behindWrites]). I/O that
/// comes after a close fails as on a sync worker: the handle is closed.
/// [AbortCall] stops what was not sent of a call whose caller gave up.
///
/// The event loop runs while something is in flight: it polls the socket
/// and the wake-up channel, which the pool's isolate signals after each
/// request, lets libsmb2 serve the socket, and goes back to the isolate's
/// messages when signalled, or every 50 ms.
final class _Async {
  final _Server server;
  final Smb2Pipeline pipeline;
  final int wakeFd;

  /// What it shares with the other workers of the pool about the link; null
  /// with a fixed window.
  final LinkBoard? board;

  /// The reads, and the writes: each direction of the link has its window.
  final _Lane reads;
  final _Lane writes;

  /// Reads and writes not finished yet, by call id.
  final Map<int, _Transfer> _transfers = {};

  /// The requests other than reads in flight, by a key of their own: a
  /// close posted without a reply has the call id 0.
  final Map<int, _Op> _ops = {};
  int _nextOp = 1;

  /// The requests other than reads that wait for one of those in flight
  /// to end ([pipelineMaxOps]), oldest first.
  final Queue<_Turn> _turns = Queue();
  bool _turning = false;

  /// Whether the call whose turn came goes sync, and waits in [_ready]:
  /// those after it wait until it is served.
  bool _syncTurn = false;

  /// The long reads that wait for the one under way, [_longNow], with the
  /// bytes of their first request if they read a whole file.
  final Queue<_LongRead> _long = Queue();
  _LongRead? _longNow;

  /// The handles with reads in flight, or calls waiting on them, by
  /// handle id.
  final Map<int, _HandleIo> _io = {};

  /// Work that makes sync calls, run in order outside libsmb2's callbacks:
  /// by [settle] after each message, and by the event loop.
  final Queue<void Function()> _ready = Queue();

  /// Whether an echo that measures the round trip alone is in flight.
  bool _seeding = false;
  bool _scheduled = false;

  /// The failure of the connection, once the event loop has seen it: the
  /// requests in flight have failed with it, and new async ones do.
  Smb2Exception? _broken;

  /// Why nothing more is sent: the connection failed, or one request on it
  /// did ([_Server.lineLost]). In the second case those in flight still
  /// get their replies, and what waits behind them is refused.
  Smb2Exception? get _down => _broken ?? server.lineLost;

  _Async(
    this.server,
    this.pipeline,
    this.wakeFd, {
    required LaneWindow read,
    required LaneWindow write,
  }) : board = read.board,
       reads = _Lane(read),
       writes = _Lane(write);

  /// Takes [c] when it is served async, or held to keep its order on its
  /// handle, and returns whether it did; the others are served sync, at
  /// once. Throws like a sync call when [c] fails before anything is
  /// queued.
  bool serve(Call c) {
    final r = c.request;
    // I/O after the close of its handle fails as on a sync worker, where
    // the close has run by then.
    if (_handleOf(r) case final id? when _io[id]?.closing ?? false) {
      throw Smb2Exception(
        'The handle is closed',
        type: Smb2ErrorType.state,
        path: server.handles[id]?.path,
      );
    }
    // A posted request (id 0) wants no answer: only closes and aborts are
    // posted.
    switch (r) {
      case ReadHandle(:final id, :final offset, :final length)
          when c.id != 0 && offset >= 0 && length > 0:
        return _onHandle(c, id);
      case ReadHandleInto(:final id, :final offset, :final length)
          when c.id != 0 && offset >= 0 && length > 0 && c.buffer != null:
        return _onHandle(c, id);
      case FsyncHandle(:final id) ||
          FtruncateHandle(:final id) ||
          WriteHandle(:final id):
        return _onHandle(c, id);
      case CloseHandle(:final id):
        _close(c, id);
        return true;
      case Stat(:final path) when c.id != 0:
        return _admit(
          c,
          () => _send(c, (done) => pipeline.stat(path, done), timed: true),
        );
      case StatVfs(:final path) when c.id != 0:
        return _admit(
          c,
          () => _send(c, (done) => pipeline.statvfs(path, done), timed: true),
        );
      case Echo() when c.id != 0:
        return _admit(
          c,
          () => _send(
            c,
            (done) => pipeline.echo((e) => done(null, e)),
            timed: true,
          ),
        );
      case ListDirectory(:final path) when c.id != 0:
        return _admit(
          c,
          () => _send(
            c,
            (done) => pipeline.list(path, (got, e) => done(got?.$3, e)),
          ),
        );
      case ListDirectoryIds(:final path) when c.id != 0:
        return _admit(c, () => _send(c, (done) => pipeline.list(path, done)));
      case Open(:final path, :final shareDelete) when c.id != 0:
        return _admit(c, () => _open(c, path, shareDelete));
      case OpenRead(
            :final path,
            :final offset,
            :final length,
            :final shareDelete,
          )
          when c.id != 0 && offset >= 0 && length > 0:
        return _admit(c, () => _openRead(c, path, offset, length, shareDelete));
      case ReadFile(:final path) when c.id != 0:
        return _admit(c, () => _readFile(c, path));
      case ReadRange(:final path, :final offset, :final length)
          when c.id != 0 && offset >= 0 && length > 0:
        return _admit(
          c,
          () =>
              _bytes(
                c,
                (done) =>
                    pipeline.readRange(path, offset, length, done, _ready.add),
              ) ||
              _readThrough(c, path, offset, length),
        );
      case final CreateFile r when c.id != 0 && c.buffer != null:
        return _admit(c, () => _create(c, r));
      case final Batch b when c.id != 0 && !server.faults.refuses(b):
        return _admit(
          c,
          () => _send(
            c,
            (done) => pipeline.batch(
              _Server._batchCall(b),
              (answer, e) => done(answer, e ?? _lost(b)),
              window: min(b.paths.length, pipelineMaxOps),
            ),
          ),
        );
      case AbortCall(:final id):
        _abort(id);
        server._aborted(id);
        return true;
      // What changes a path is served sync, an open for writing too, which
      // creates the file or empties it. It keeps its order with the calls
      // sent before it that still wait their turn, and with the writes
      // before it to the same path, as on a sync worker.
      case Mutation() || Mkdir() || Symlink()
          when c.id != 0 && (_turns.isNotEmpty || _behindWrites(c)):
        return _admit(c, () => false);
      default:
        return false;
    }
  }

  /// The handle of the I/O request [r]; null for the others.
  static int? _handleOf(Request<Object?> r) => switch (r) {
    ReadHandle(:final id) ||
    ReadHandleInto(:final id) ||
    WriteHandle(:final id) ||
    FsyncHandle(:final id) ||
    FtruncateHandle(:final id) => id,
    _ => null,
  };

  /// After a message or a sync call: runs what waits outside the
  /// callbacks, and the event loop while something is in flight.
  void settle() {
    _runReady();
    _kick();
  }

  /// Serves the connection until nothing is in flight, or it fails: before
  /// the worker closes its handles and logs off. Returns false when [limit]
  /// passed first.
  bool drain(Duration limit) {
    final clock = Stopwatch()..start();
    while (true) {
      _runReady();
      if (pipeline.pending == 0 || _broken != null) break;
      final left = limit - clock.elapsed;
      if (left <= Duration.zero) return false;
      try {
        if (pipeline.service(
          wakeFd,
          WakeChannel.pollEvents,
          min(1000, left.inMilliseconds + 1),
        )) {
          WakeChannel.drain(wakeFd);
        }
      } on Smb2Exception catch (e) {
        _break(e);
      }
    }
    _runReady();
    return true;
  }

  // ─── Handles ─────────────────────────────────────────────────────────────

  /// Serves [c], a call on handle [id], or holds it behind what came
  /// before it on the handle and is not done ([_HandleIo.holds]). Returns
  /// false for a call that runs sync at once: a flush or a truncation with
  /// nothing before it.
  bool _onHandle(Call c, int id) {
    final io = _io[id];
    if (io != null && (io.waiting.isNotEmpty || io.holds(c)) ||
        _duringLong(c, id)) {
      if (_down case final e?) throw e;
      (_io[id] ??= _HandleIo()).waiting.add(c);
      return true;
    }
    if (!_isTransfer(c)) return false;
    _transfer(c);
    return true;
  }

  /// Whether [c] changes, through handle [id], a file that a long read sent
  /// before it is not done with.
  bool _duringLong(Call c, int id) {
    final changes = switch (c.request) {
      WriteHandle(:final ordered) => ordered,
      FtruncateHandle() => true,
      _ => false,
    };
    if (!changes) return false;
    final path = server.handles[id]?.path;
    return path != null &&
        _ops.values.any(
          (o) =>
              o is _LongRead &&
              o.call.id < c.id &&
              pathKey(o.path) == pathKey(path),
        );
  }

  /// Whether [c] is a read or a write the lanes carry; one of nothing, or
  /// of a range that is not one, goes sync, which answers or refuses it.
  static bool _isTransfer(Call c) => switch (c.request) {
    ReadHandle(:final offset, :final length) =>
      c.id != 0 && offset >= 0 && length > 0,
    ReadHandleInto(:final offset, :final length) ||
    WriteHandle(
      :final offset,
      :final length,
    ) => c.id != 0 && offset >= 0 && length > 0 && c.buffer != null,
    _ => false,
  };

  /// Starts the read or the write [c].
  void _transfer(Call c) {
    switch (c.request) {
      case ReadHandle(:final id, :final offset, :final length):
        _startRead(c, id, offset, length);
      case ReadHandleInto(:final id, :final offset, :final length):
        _startRead(c, id, offset, length, into: c.buffer);
      case WriteHandle(:final id, :final offset, :final length):
        final h = server._handle(id, 'Write');
        if (_down case final e?) throw e;
        final buf = Pointer<Uint8>.fromAddress(c.buffer!);
        _launch(
          _Transfer(c, id, h, offset, length, buf, owned: false, write: true),
        );
      default:
        throw _misrouted(c.request);
    }
  }

  /// Starts what waits on handle [id] once what came before it is done:
  /// the reads and writes that nothing in flight holds, then a barrier (a
  /// close, a flush or a truncation) once nothing is in flight on the
  /// handle, then what follows it once it has run. May run in a callback: a barrier that
  /// is a sync call goes to [_ready].
  void _advance(int id) {
    final io = _io[id];
    if (io == null) return;
    while (io.waiting.isNotEmpty) {
      final c = io.waiting.first;
      if (io.holds(c) || _duringLong(c, id)) return;
      io.waiting.removeFirst();
      if (_isTransfer(c)) {
        _guard(c, () => _transfer(c));
        continue;
      }
      if (c.request is CloseHandle) {
        _sendClose(c, id);
        continue;
      }
      io.barrier = true;
      _ready.add(() {
        _serveNow(c);
        io.barrier = false;
        _advance(id);
        _nextTurns();
      });
      return;
    }
    if (io.idle && !io.closing) _io.remove(id);
  }

  /// The read or the write [r] is done: what waited on its handle may
  /// start, and after a write what waited for it to land.
  void _ioDone(_Transfer r) {
    final io = _io[r.handleId];
    if (io != null) {
      io.running.remove(r);
      _advance(r.handleId);
    }
    if (r.write) _nextTurns();
  }

  /// A [CloseHandle] of handle [id]: sent once the I/O sent before it is
  /// back, as a reply writes to the handle the close frees. The I/O that
  /// comes after it fails ([serve]).
  void _close(Call c, int id) {
    final io = _io[id];
    if (io != null) {
      io.closing = true;
      if (!io.idle) {
        io.waiting.add(c);
        return;
      }
    }
    _sendClose(c, id);
  }

  /// Sends the close of handle [id], whose I/O is back, and answers [c]
  /// once the server has closed the file, as a sync close does. A failure
  /// answers the same, unless the close reports it ([CloseHandle.reports]).
  void _sendClose(Call c, int id) {
    _io.remove(id);
    final h = server.handles.remove(id);
    // After a failure of the connection the handle stays the client's,
    // which closes it when it disconnects.
    if (h == null || _down != null) {
      server._reply(c, null);
      return;
    }
    _admit(c, () {
      try {
        _inFlight(c, (ended) {
          pipeline.close(
            h,
            (e) => ended((mine) {
              if (!mine) return;
              final reports = (c.request as CloseHandle).reports;
              if (e != null && reports) return server._fail(c, e);
              server._reply(c, null);
            }),
          );
          return true;
        }, close: true);
      } catch (_) {
        // Not queued: the client closes it when it disconnects.
        server._reply(c, null);
      }
      return true;
    }, close: true);
  }

  /// Closes handle [id], of an open whose caller gave up before it heard of
  /// the handle, and calls [then] once the server has.
  void _closeQuietly(int id, void Function() then) {
    _io.remove(id);
    final h = server.handles.remove(id);
    if (h == null || _broken != null) return then();
    _closeNative(h, then);
  }

  /// Closes [h], a handle the worker does not keep, and calls [then].
  void _closeNative(Smb2Handle h, [void Function() then = _nothing]) {
    try {
      pipeline.close(h, (_) => then());
    } on Smb2Exception {
      // The client closes it when it disconnects.
      then();
    }
  }

  static void _nothing() {}

  // ─── Requests other than reads ───────────────────────────────────────────

  /// Starts [c] with [start] while fewer than [pipelineMaxOps] requests
  /// other than reads and writes are in flight, none waits before it and
  /// the writes to its path have landed ([_behindWrites]); else [c] waits
  /// its turn. Returns false when [start] does, having sent nothing:
  /// the call goes sync.
  bool _admit(Call c, bool Function() start, {bool close = false}) {
    if (_down case final e?) throw e;
    if (_turns.isNotEmpty ||
        _ops.length >= pipelineMaxOps ||
        _behindWrites(c)) {
      _turns.add(_Turn(c, start, close: close));
      return true;
    }
    return start();
  }

  /// Whether a write sent before [c], through a handle, to the path [c] is
  /// about has not landed yet: a stat, a listing or a rename that follows a
  /// write its caller did not await sees it done, as on a sync worker. The
  /// pool's own transfers, which nothing can follow before they end, hold
  /// nobody ([WriteHandle.ordered]).
  ///
  /// Or, for a change, whether a whole-file read or a long range of the path
  /// is not over, its file closed: the change would land halfway through it,
  /// or be refused as the file is open.
  bool _behindWrites(Call c) {
    if (_io.isEmpty && _ops.isEmpty) return false;
    final (paths, below) = switch (c.request) {
      final Mutation m => (m.conflicts, m.coversTree),
      Stat(:final path) ||
      Open(:final path) ||
      OpenRead(:final path) ||
      ReadFile(:final path) ||
      ReadRange(:final path) => ([path], false),
      ListDirectory(:final path) ||
      ListDirectoryIds(:final path) => ([path], true),
      _ => (const <String>[], false),
    };
    if (paths.isEmpty) return false;
    final keys = [for (final p in paths) pathKey(p)];
    bool before(Call w) => switch (w.request) {
      WriteHandle(:final ordered) => ordered && w.id < c.id,
      _ => false,
    };
    bool about(String path) {
      final other = pathKey(path);
      return keys.any(
        (key) =>
            other == key || below && (key.isEmpty || other.startsWith('$key/')),
      );
    }

    if (c.request is Mutation &&
        _ops.values.any((o) => o is _LongRead && about(o.path))) {
      return true;
    }
    return _io.entries.any(
      (e) =>
          (e.value.running.any((r) => before(r.call)) ||
              e.value.waiting.any(before)) &&
          about(server.handles[e.key]?.path ?? ''),
    );
  }

  /// Starts the calls that wait their turn while there is room. Runs in
  /// the callbacks too: one that has to go sync goes to [_ready], and the
  /// ones behind it start once it is served.
  void _nextTurns() {
    if (_turning || _syncTurn) return;
    if (server.lineLost case final e?) {
      final turns = _turns.toList();
      _turns.clear();
      for (final t in turns) {
        t.close ? server._reply(t.call, null) : server._fail(t.call, e);
      }
      return;
    }
    _turning = true;
    try {
      while (_turns.isNotEmpty &&
          _ops.length < pipelineMaxOps &&
          _down == null &&
          !_behindWrites(_turns.first.call)) {
        final t = _turns.removeFirst();
        try {
          if (!t.start()) {
            _syncTurn = true;
            _ready.add(() {
              _serveNow(t.call);
              _syncTurn = false;
              _nextTurns();
            });
            break;
          }
        } on Smb2Exception catch (e) {
          t.close ? server._reply(t.call, null) : server._fail(t.call, e);
        } catch (e) {
          server._fail(
            t.call,
            Smb2Exception('Unexpected worker error: $e', cause: e),
          );
        }
      }
    } finally {
      _turning = false;
    }
    // One that failed as it was sent may have lost the line.
    if (server.lineLost != null && _turns.isNotEmpty) _nextTurns();
  }

  /// Registers [c] as in flight and has [queue] send it, whose callback
  /// answers it through `ended`: that takes [c] off, runs the answer with
  /// whether [c] was still there to answer ([_break] answers those it takes
  /// off), and starts the calls that wait their turn.
  ///
  /// Returns false when [queue] does, and throws when it throws: nothing was
  /// sent, and [c] is not in flight.
  bool _inFlight(
    Call c,
    bool Function(void Function(void Function(bool mine) answer) ended) queue, {
    bool close = false,
    bool timed = false,
  }) {
    final key = _nextOp++;
    _ops[key] = _Op(c, close: close, timed: timed);
    var queued = false;
    try {
      return queued = queue((answer) {
        if (!timed) board?.moved();
        answer(_ops.remove(key) != null);
        _nextTurns();
      });
    } finally {
      if (!queued) _ops.remove(key);
    }
  }

  /// Whether a request sent now goes out with nothing ahead of it whose
  /// reply takes longer than the round trip: no sub-read, and no listing,
  /// open, close or whole-file read. Only then does its reply time the
  /// link alone, and not a queue the windows would grow to cover.
  bool get _quiet =>
      reads.inFlight == 0 &&
      writes.inFlight == 0 &&
      !_ops.values.any((o) => o.busy && !o.timed);

  /// Queues [c] with [queue], answering it from the callback. A [timed]
  /// request, which the server answers at once, measures the round trip
  /// when no sub-read is ahead of it.
  bool _send(
    Call c,
    void Function(void Function(Object?, Smb2Exception?) done) queue, {
    bool timed = false,
  }) {
    final at = timed && _quiet ? board?.now : null;
    return _inFlight(c, timed: timed, (ended) {
      queue(
        (value, e) => ended((mine) {
          if (!mine) return;
          if (at != null && e == null) board!.quiet(board!.now - at);
          e == null ? server._reply(c, value) : server._fail(c, e);
        }),
      );
      return true;
    });
  }

  /// Queues the [CreateFile] [c], as [Smb2Pipeline.create]; false when one
  /// request cannot carry it (it goes sync, which answers so).
  bool _create(Call c, CreateFile r) => _inFlight(
    c,
    (ended) => pipeline.create(
      r.path,
      Pointer<Uint8>.fromAddress(c.buffer!),
      r.length,
      r.modifiedUs,
      (e) => ended((mine) {
        if (!mine) return;
        final failure = e ?? _lost(c.request);
        failure == null ? server._reply(c, true) : server._fail(c, failure);
      }),
    ),
  );

  /// The injected loss of the reply to [r]; null when there is none.
  Smb2Exception? _lost(Request<Object?> r) => server.faults.loseReply(r)
      ? const Smb2Exception(
          'Injected loss of the reply',
          type: Smb2ErrorType.connection,
        )
      : null;

  /// Queues the open [c] of [path], as [Smb2Pipeline.open], and answers
  /// the file it keeps.
  bool _open(Call c, String path, bool shareDelete) => _inFlight(c, (ended) {
    pipeline.open(
      path,
      shareDelete: shareDelete,
      (h, e) => ended((mine) {
        if (h != null && (!mine || _broken != null)) {
          // Answered already: nobody else will close the file.
          _closeNative(h);
          if (mine) server._fail(c, _broken!);
        } else if (mine) {
          h == null ? server._fail(c, e!) : server._reply(c, server._keep(h));
        }
      }),
    );
    return true;
  });

  /// Queues the read [c] with [queue], which answers the bytes in a buffer
  /// of the worker's own, and answers them; false when [queue] sent
  /// nothing.
  bool _bytes(
    Call c,
    bool Function(void Function((int, int)?, Smb2Exception?) done) queue,
  ) {
    return _inFlight(
      c,
      (ended) =>
          queue((bytes, e) => ended((mine) => _answerBytes(c, mine, bytes, e))),
    );
  }

  /// Answers [c], when it is still there to answer ([mine]), with [bytes],
  /// the address of a buffer and the bytes in it, or with [e].
  void _answerBytes(Call c, bool mine, (int, int)? bytes, Smb2Exception? e) {
    if (!mine) {
      if (bytes case (final address, _)) _free(address);
    } else if (bytes case (final address, final n)) {
      server._reply(c, NativeBytes(address, n));
    } else {
      server._fail(c, e!);
    }
  }

  /// Times the first read of a file or range about to go out: call the
  /// function returned with the bytes it brought and those there are in all,
  /// which tells the window what the link carries.
  void Function(int n, int of) _burst() {
    final board = this.board;
    if (board == null) return (_, _) {};
    final timed = _quiet && board.startup(write: false);
    final at = board.now;
    return (n, of) {
      board.moved();
      if (timed) board.carried(n, board.now - at, of: of, write: false);
    };
  }

  static void _free(int address) {
    if (address != 0) malloc.free(Pointer<Uint8>.fromAddress(address));
  }

  // ─── Whole files and long ranges ─────────────────────────────────────────

  /// Starts the whole-file read [c] of [path], as [Smb2Pipeline.readFile].
  /// What its first request does not bring comes through a handle, in
  /// sub-reads within the window ([_readOn]): the bytes of a large file in
  /// one go fill the queues of the link, and every other call, on any line
  /// of the pool, would wait behind them.
  bool _readFile(Call c, String path) {
    final l = _LongRead(c, path);
    _ops[l.key = _nextOp++] = l;
    var queued = false;
    try {
      return queued = pipeline.readFile(
        path,
        (bytes, e) => _endLong(l, bytes, e),
        _ready.add,
        more: (address, n, file) {
          board?.moved();
          l
            ..busy = false
            ..address = address
            ..got = n
            ..file = file;
          if (!_ops.containsKey(l.key)) return _endLong(l, null, null);
          if (_stopped(l) case final e?) return _endLong(l, null, e);
          _long.add(l);
          _nextLong();
        },
      );
    } finally {
      if (!queued) _ops.remove(l.key);
    }
  }

  /// Starts the read [c] of [length] bytes of [path] from [offset], more
  /// than one request carries: through a handle, as [_readFile].
  bool _readThrough(Call c, String path, int offset, int length) {
    final l = _LongRead(c, path, offset: offset, length: length)..busy = false;
    _ops[l.key = _nextOp++] = l;
    _long.add(l);
    _nextLong();
    return true;
  }

  /// Starts the next long read when none is under way: one at a time, as
  /// each fills the window by itself, and holds its file open and a buffer
  /// of all its bytes.
  void _nextLong() {
    while (_longNow == null && _long.isNotEmpty) {
      final l = _longNow = _long.removeFirst();
      try {
        if (_down case final e?) throw e;
        if (l.call.abandoned) throw _abandoned(l.path);
        l.file == null ? _openLong(l) : _readOn(l);
      } on Smb2Exception catch (e) {
        _endLong(l, null, e);
      } catch (e) {
        _endLong(
          l,
          null,
          Smb2Exception('Unexpected worker error: $e', cause: e),
        );
      }
    }
  }

  /// Ends [l]: answers it with [bytes], the address of a buffer and the
  /// bytes in it, or with [e], unless it was answered when the connection
  /// failed ([_break]); frees what it holds, and starts what waited for it.
  void _endLong(_LongRead l, (int, int)? bytes, Smb2Exception? e) {
    final mine = _ops.remove(l.key) != null;
    board?.moved();
    _free(l.address);
    l.address = 0;
    if (mine && bytes != null) {
      server._reply(l.call, NativeBytes(bytes.$1, bytes.$2));
    } else {
      if (bytes != null) _free(bytes.$1);
      if (mine) server._fail(l.call, e!);
    }
    if (identical(_longNow, l)) _longNow = null;
    if (_broken != null) return;
    for (final id in _io.keys.toList()) {
      _advance(id);
    }
    _nextLong();
    _nextTurns();
  }

  /// Why [l] goes no further: the connection failed, or its caller gave up.
  Smb2Exception? _stopped(_LongRead l) =>
      _broken ?? (l.call.abandoned ? _abandoned(l.path) : null);

  /// Reads on the file of [l], of which its first request brought the first
  /// bytes: one more request brings the rest when it can, or the open brings
  /// the next part.
  void _readOn(_LongRead l) {
    final size = l.file!.size, n = l.got;
    final all = allocateBytes(size, 'the read', l.path);
    final head = Pointer<Uint8>.fromAddress(l.address);
    all.asTypedList(n).setAll(0, head.asTypedList(n));
    malloc.free(head);
    l
      ..address = all.address
      ..want = size;
    final came = _burst();
    l.busy = true;
    if (pipeline.readInto(l.path, n, all + n, size - n, (
      more,
      file,
      e, {
      link = false,
    }) {
      l.busy = false;
      if (link) return _openOn(l);
      if (e != null) return _endLong(l, null, e);
      came(more, size);
      if (_stopped(l) case final e?) return _endLong(l, null, e);
      if (!l.file!.isStill(file!, writing: false)) return _readAgain(l);
      l.got += more;
      // A short read, unless it brought nothing: the file ended first.
      if (more > 0 && l.got < l.want) return _openOn(l);
      _endWhole(l);
    })) {
      return;
    }
    final queued = pipeline.openReadInto(l.path, n, all + n, size - n, (
      opened,
      e, {
      link = false,
    }) {
      l.busy = false;
      if (opened != null) came(opened.n, size);
      if (link) return _openOn(l);
      _openedOn(l, opened?.handle, e, more: opened?.n);
    });
    if (!queued) _openOn(l);
  }

  /// [_readOn] with an open of its own: the path is a link, or one request
  /// does not carry the open and a read.
  void _openOn(_LongRead l) {
    if (_stopped(l) case final e?) return _endLong(l, null, e);
    l.busy = true;
    try {
      pipeline.open(l.path, (h, e) {
        l.busy = false;
        _openedOn(l, h, e);
      });
    } on Smb2Exception catch (e) {
      _endLong(l, null, e);
    }
  }

  /// The file of the whole-file read [l] is open again as [h], or failed to
  /// with [e]: reads what is left after its bytes and those the open
  /// brought, [more] (null when it brought none to look at).
  void _openedOn(_LongRead l, Smb2Handle? h, Smb2Exception? e, {int? more}) {
    if (h == null) return _endLong(l, null, e);
    if (_stopped(l) case final e?) return _closeLong(l, h, e);
    if (!l.file!.isStill(identityOf(h), writing: false)) {
      _closeNative(h);
      return _readAgain(l);
    }
    l.got += more ?? 0;
    // No bytes: the file ended first.
    if (more == 0 || l.got >= l.want) return _closeLong(l, h, null);
    _readRest(l, h);
  }

  /// Another file took the place of that of [l]: reads it whole, from the
  /// start.
  void _readAgain(_LongRead l) => _ready.add(() {
    try {
      if (_stopped(l) case final e?) throw e;
      _endLong(
        l,
        readOpenedNative(server.client, l.path, length: _wholeFile),
        null,
      );
    } on Smb2Exception catch (e) {
      _endLong(l, null, e);
    }
  });

  /// Opens the file of [l], a long range, whose first bytes come with it.
  void _openLong(_LongRead l) {
    final came = _burst();
    l.busy = true;
    final queued = pipeline.openRead(l.path, l.offset, l.length!, (opened, e) {
      l.busy = false;
      if (opened == null) return _endLong(l, null, e);
      came(opened.n, opened.want);
      l
        ..address = opened.address
        ..got = opened.n
        ..want = opened.want;
      if (_stopped(l) case final e?) return _closeLong(l, opened.handle, e);
      l.got >= l.want
          ? _closeLong(l, opened.handle, null)
          : _readRest(l, opened.handle);
    }, _ready.add);
    if (queued) return;
    // Too few credits for it at the moment: sync, which waits for them.
    _ready.add(() {
      try {
        if (_stopped(l) case final e?) throw e;
        final bytes = readOpenedNative(
          server.client,
          l.path,
          offset: l.offset,
          length: l.length!,
        );
        _endLong(l, bytes, null);
      } on Smb2Exception catch (e) {
        _endLong(l, null, e);
      }
    });
  }

  /// Reads the bytes of [l] it does not have yet through [h], in sub-reads
  /// within the window.
  void _readRest(_LongRead l, Smb2Handle h) => _launch(
    _Transfer(
      l.call,
      // A handle nobody else knows of.
      -_nextOp++,
      h,
      l.offset + l.got,
      l.want - l.got,
      Pointer<Uint8>.fromAddress(l.address) + l.got,
      owned: false,
      long: true,
      then: (r) {
        _io.remove(r.handleId);
        l.got += r.end;
        _closeLong(l, h, r.error ?? _stopped(l));
      },
    ),
  );

  /// Ends [l] with its bytes.
  void _endWhole(_LongRead l) {
    final bytes = (l.address, l.got);
    l.address = 0;
    _endLong(l, bytes, null);
  }

  /// Closes [h] and ends [l], with its bytes or with [failure], once the
  /// server has closed the file, as a sync read does: a change to the file
  /// may follow. How the close went changes nothing: the bytes are there.
  void _closeLong(_LongRead l, Smb2Handle h, Smb2Exception? failure) {
    void end() {
      failure != null ? _endLong(l, null, failure) : _endWhole(l);
    }

    if (failure == null) l.whole = true;
    // The client closes it when it disconnects.
    if (_broken != null) return end();
    l.busy = true;
    try {
      pipeline.close(h, (_) => end());
    } on Smb2Exception {
      end();
    }
  }

  /// Queues the [OpenRead] [c], as [Smb2Pipeline.openRead]: answered from
  /// the callback when the compound brought every byte asked for, else
  /// once the rest is read through the handle, as a read of it.
  bool _openRead(
    Call c,
    String path,
    int offset,
    int length,
    bool shareDelete,
  ) {
    final came = _burst();
    return _inFlight(
      c,
      (ended) => pipeline.openRead(
        path,
        offset,
        length,
        (opened, e) => ended((mine) {
          if (opened == null) {
            if (mine) server._fail(c, e!);
            return;
          }
          came(opened.n, opened.want);
          if (!mine || _broken != null) {
            // Answered already: nobody else will close the file.
            if (opened.address != 0) {
              malloc.free(Pointer<Uint8>.fromAddress(opened.address));
            }
            _closeNative(opened.handle);
            if (mine) server._fail(c, _broken!);
            return;
          }
          final file = server._keep(opened.handle);
          if (opened.n >= opened.want) {
            // A short read cuts the bytes the open brought, as on a sync
            // worker.
            server._reply(c, (
              file,
              NativeBytes(opened.address, server.faults.readLength(opened.n)),
            ));
            return;
          }
          // The rest through the handle, in sub-reads within the window, as
          // any read of it.
          _launch(
            _Transfer(
              c,
              file.id,
              opened.handle,
              offset + opened.n,
              opened.want - opened.n,
              Pointer<Uint8>.fromAddress(opened.address) + opened.n,
              owned: false,
              then: (r) => _opened(r, file, opened),
            ),
          );
        }),
        _ready.add,
        shareDelete: shareDelete,
      ),
    );
  }

  /// Answers the [OpenRead] whose rest [r] read into the buffer of
  /// [opened], kept as [file]: the file and the bytes; or, failed or
  /// abandoned, closes the file its caller never hears of.
  void _opened(_Transfer r, Opened file, OpenedRead opened) {
    final failure = r.error ?? (r.aborted ? _abandoned(r.handle.path) : null);
    if (failure != null || r.answered) {
      malloc.free(Pointer<Uint8>.fromAddress(opened.address));
      if (r.answered) return _closeQuietly(file.id, _nothing);
      r.answered = true;
      // Answered once the file is closed: a change to it may follow. In
      // flight until then, or a connection that breaks meanwhile would leave
      // it without an answer.
      _inFlight(r.call, (ended) {
        _closeQuietly(
          file.id,
          () => ended((mine) {
            if (mine) server._fail(r.call, failure!);
          }),
        );
        return true;
      });
      return;
    }
    r.answered = true;
    final got = opened.n + r.end;
    server._reply(r.call, (
      file,
      NativeBytes(opened.address, server.faults.readLength(got)),
    ));
  }

  /// Stops what was not sent of the call sent as [id], whose caller gave
  /// up: the sub-reads of a read, or the call itself while it waits its
  /// turn or for its handle. A call of one request in flight answers with
  /// its result, which the pool's isolate frees (an open's file is closed);
  /// a read of a whole file, of several, sends no more of them.
  void _abort(int id) {
    for (final op in _ops.values) {
      if (op.call.id == id) op.call.abandoned = true;
    }
    final long = _long.where((l) => l.call.id == id).firstOrNull;
    if (long != null) {
      _long.remove(long);
      _endLong(long, null, _abandoned(long.path));
      return;
    }
    final r = _transfers[id];
    if (r != null) {
      r.aborted = true;
      _finish(r);
      return;
    }
    final turn = _turns.where((t) => t.call.id == id && !t.close).firstOrNull;
    if (turn != null) {
      _turns.remove(turn);
      server._fail(turn.call, _abandoned(null));
      return;
    }
    for (final MapEntry(key: handle, value: io) in _io.entries.toList()) {
      final c = io.waiting
          .where((c) => c.id == id && c.request is! CloseHandle)
          .firstOrNull;
      if (c == null) continue;
      io.waiting.remove(c);
      server._fail(c, _abandoned(server.handles[handle]?.path));
      // A barrier gone may let the reads after it start, and a write gone
      // what waited for it.
      _advance(handle);
      _nextTurns();
      return;
    }
  }

  static Smb2Exception _abandoned(String? path) => Smb2Exception(
    'The call was abandoned',
    type: Smb2ErrorType.cancelled,
    path: path,
  );

  /// Serves [c] sync, outside the callbacks, and answers it; one cancelled
  /// while it waited, whose [AbortCall] is still to be read, is not sent.
  void _serveNow(Call c) {
    try {
      if (_down case final e?) throw e;
      // The cancellation that stops a write halfway is that of this call.
      server._serving = c.id;
      if (server._cancelledMeanwhile()) throw _abandoned(null);
      server._reply(c, server._run(c.request, c.buffer));
    } on Smb2Exception catch (e) {
      server._fail(c, e);
    } catch (e) {
      server._fail(c, Smb2Exception('Unexpected worker error: $e', cause: e));
    }
  }

  /// Runs [start] for [c], failing [c] with what it throws: in a callback,
  /// where nothing may be thrown.
  void _guard(Call c, void Function() start) {
    try {
      start();
    } on Smb2Exception catch (e) {
      server._fail(c, e);
    } catch (e) {
      server._fail(c, Smb2Exception('Unexpected worker error: $e', cause: e));
    }
  }

  void _runReady() {
    while (_ready.isNotEmpty) {
      final work = _ready.removeFirst();
      try {
        work();
      } catch (_) {
        // Each piece answers its own call; this is the last guard.
      }
    }
  }

  // ─── Reads and writes ───────────────────────────────────────────────────────────────

  /// Reads into a buffer of its own, or into the caller's at [into] (a
  /// [ReadHandleInto]), which it neither frees nor answers with.
  void _startRead(Call c, int id, int offset, int length, {int? into}) {
    final h = server._handle(id, 'Read');
    if (_down case final e?) throw e;
    if (server.faults.emptyRead()) {
      server._reply(c, into == null ? const NativeBytes(0, 0) : 0);
      return;
    }
    final n = server.faults.readLength(length);
    final buf = into != null
        ? Pointer<Uint8>.fromAddress(into)
        : allocateBytes(n, 'the read', h.path);
    _launch(_Transfer(c, id, h, offset, n, buf, owned: into == null));
  }

  /// The lane of [r].
  _Lane _laneOf(_Transfer r) => r.write ? writes : reads;

  /// Puts [r] in line for its sub-reads or sub-writes, as I/O in flight on
  /// its handle.
  void _launch(_Transfer r) {
    final lane = _laneOf(r);
    _transfers[r.call.id] = r;
    (_io[r.handleId] ??= _HandleIo()).running.add(r);
    lane.toSend.add(r);
    board?.starting(lane.window.line, write: r.write, whole: r.long);
    if (board?.roundTrip == 0 && !_seeding && _quiet) _seedRtt();
    _refill(lane);
  }

  /// Measures the round trip as the worker starts, before the window has
  /// one to size itself with: five echoes, one after the other, of which
  /// the window keeps the fastest. The first ones also carry the warm-up
  /// of the worker's own code, milliseconds where the loopback's round
  /// trip is a tenth of one.
  void seed() {
    _seedRtt(again: 4);
    _kick();
  }

  /// Measures the round trip with an echo, which the server answers at
  /// once, so it costs the round trip alone; [again] more follow, one
  /// after the other, unless sub-reads went out meanwhile. Also ahead of
  /// the sub-reads of a read that finds the window with no round trip,
  /// after a long idle.
  void _seedRtt({int again = 0}) {
    final board = this.board!;
    final at = board.now;
    final quiet = _quiet;
    _seeding = true;
    try {
      pipeline.echo((e) {
        _seeding = false;
        if (e != null) return;
        // Behind a listing or an open, it times their replies too.
        if (quiet) board.quiet(board.now - at);
        if (again > 0 && _quiet && _broken == null) {
          _seedRtt(again: again - 1);
        }
      });
    } on Smb2Exception {
      // The requests that follow meet the failure, if it lasts.
      _seeding = false;
    }
  }

  /// Sends an echo behind the transfers in flight, unless a worker of the
  /// pool has one there: it waits as long as any short call would, which is
  /// what sizes the window.
  void _probeQueue() {
    final board = this.board;
    if (board == null || _down != null) return;
    final at = board.takeProbe();
    if (at == null) return;
    try {
      pipeline.echo((e) => board.echoed(at, ok: e == null));
    } on Smb2Exception {
      board.echoed(at, ok: false);
    }
  }

  /// Sends sub-reads or sub-writes of [lane], oldest call first, while its
  /// window has room; always one when nothing is in flight. Runs again when
  /// a callback asks for it while it runs (one may complete before its call
  /// returns).
  void _refill(_Lane lane) {
    if (lane.refilling) {
      lane.again = true;
      return;
    }
    lane.refilling = true;
    final window = lane.window;
    try {
      do {
        lane.again = false;
        var full = false;
        while (lane.toSend.isNotEmpty) {
          final r = lane.toSend.first;
          final room = window.room;
          final range = r.take(room.part);
          if (range == null) {
            lane.toSend.removeFirst();
            continue;
          }
          final (start, n) = range;
          if (lane.inFlight > 0 && lane.inFlight + n > room.window) {
            r.retries.add(range);
            full = true;
            break;
          }
          _sendPart(lane, r, start, n);
        }
        if (full) board?.limited(write: window.write);
      } while (lane.again);
    } finally {
      lane.refilling = false;
    }
  }

  /// Sends the sub-read, or the sub-write, of [n] bytes at [start] of [r].
  void _sendPart(_Lane lane, _Transfer r, int start, int n) {
    final burst = lane.burst(n, board, alone: _quiet);
    r.inFlight++;
    lane.inFlight += n;
    final send = r.write ? pipeline.write : pipeline.read;
    try {
      send(
        r.handle,
        r.buf + start,
        server.faults.subReadLength(n),
        r.offset + start,
        (got, e) {
          if (burst != null && got == n) {
            lane.burstAt = null;
            board!.carried(
              burst.$1,
              board!.now - burst.$2,
              of: lane.moving(r),
              write: r.write,
            );
          }
          _landed(lane, r, start, n, got, e);
        },
      );
    } on Smb2Exception catch (e) {
      _landed(lane, r, start, n, 0, e);
    }
  }

  /// The reply to the part of [n] bytes at [start] of [r]: [got] bytes read
  /// or written, or [e].
  void _landed(
    _Lane lane,
    _Transfer r,
    int start,
    int n,
    int got,
    Smb2Exception? e,
  ) {
    r.inFlight--;
    lane.inFlight -= n;
    board?.active(lane.window.line, write: r.write, whole: r.long);
    _probeQueue();
    if (e != null) {
      r.error ??= e;
    } else if (got == 0 && r.write) {
      r.error ??= Smb2Exception(
        'Write made no progress at ${r.offset + start}',
        type: Smb2ErrorType.io,
        path: r.handle.path,
      );
    } else if (got == 0) {
      if (start < r.end) r.end = start;
    } else if (got < n) {
      r.retries.add((start + got, n - got));
      // A later sub-read may have come back first, past the end, and taken
      // the read off the queue: put it back for the rest.
      if (r.sending && !lane.toSend.contains(r)) lane.toSend.add(r);
    }
    _finish(r);
    _refill(lane);
  }

  /// Answers [r] once nothing of it is in flight or left to send, and frees
  /// its buffer unless the answer carries it.
  void _finish(_Transfer r) {
    if (r.finished || r.inFlight > 0 || r.sending) return;
    r.finished = true;
    _transfers.remove(r.call.id);
    _answer(r);
    // After the answer: what waited on the handle may start, a close too.
    _ioDone(r);
  }

  void _answer(_Transfer r) {
    if (r.then case final then?) {
      then(r);
      return;
    }
    if (r.answered) {
      r.free();
      return;
    }
    r.answered = true;
    if (r.error case final e?) {
      r.free();
      server._fail(r.call, e);
    } else if (r.aborted) {
      r.free();
      server._fail(
        r.call,
        Smb2Exception(
          'The ${r.write ? 'write' : 'read'} was abandoned',
          type: Smb2ErrorType.cancelled,
          path: r.handle.path,
        ),
      );
    } else if (r.write) {
      server._reply(r.call, null);
    } else if (!r.owned) {
      server._reply(r.call, r.end);
    } else if (r.end == 0) {
      r.free();
      server._reply(r.call, const NativeBytes(0, 0));
    } else {
      server._reply(r.call, NativeBytes(r.buf.address, r.end));
    }
  }

  void _kick() {
    if (_scheduled || _broken != null || pipeline.pending == 0) return;
    _scheduled = true;
    Timer.run(_pump);
  }

  void _pump() {
    _scheduled = false;
    if (!server.client.isConnected) return;
    final clock = Stopwatch()..start();
    while (pipeline.pending > 0 && _broken == null) {
      final bool woke;
      try {
        woke = pipeline.service(wakeFd, WakeChannel.pollEvents, 1000);
      } on Smb2Exception catch (e) {
        _break(e);
        break;
      }
      // The message that signalled is queued before the timer below.
      if (woke) WakeChannel.drain(wakeFd);
      _runReady();
      if (woke || clock.elapsedMilliseconds >= 50) break;
    }
    // What the last service left, a failure's too.
    _runReady();
    _kick();
  }

  /// Fails everything in flight with [e]: the worker is about to drop the
  /// connection.
  void lose(Smb2Exception e) {
    if (_broken == null) _break(e);
  }

  /// The connection failed under the event loop, which closed its socket:
  /// everything in flight fails with [e], and so does what waits its turn.
  /// libsmb2 still holds the sub-reads' buffers, which no byte reaches any
  /// more; their callbacks free the worker's own, with a shutdown at the
  /// latest when the worker disconnects. A close answers at once: the
  /// handle stays the client's, which closes it when it disconnects.
  void _break(Smb2Exception e) {
    _broken = e;
    reads.toSend.clear();
    writes.toSend.clear();
    for (final r in _transfers.values) {
      r.error ??= e;
      if (!r.answered) {
        r.answered = true;
        if (!r.long) server._fail(r.call, e);
      }
    }
    for (final l in _ops.values.whereType<_LongRead>().toList()) {
      // Only its close was awaited.
      if (!l.whole) continue;
      _ops.remove(l.key);
      server._reply(l.call, NativeBytes(l.address, l.got));
      l.address = 0;
    }
    final calls = [
      for (final op in _ops.values) (op.call, op.close),
      for (final t in _turns) (t.call, t.close),
    ];
    _ops.clear();
    _turns.clear();
    for (final (c, close) in calls) {
      close ? server._reply(c, null) : server._fail(c, e);
    }
    for (final l in _long) {
      _free(l.address);
    }
    _long.clear();
    final io = _io.entries.toList();
    _io.clear();
    for (final MapEntry(key: id, value: h) in io) {
      for (final c in h.waiting) {
        if (c.request is CloseHandle) {
          server.handles.remove(id);
          server._reply(c, null);
        } else {
          server._fail(c, e);
        }
      }
    }
    // A read with nothing in flight gets no callback any more: free its
    // buffer here (or, for a stream's start, its first chunk's), now that
    // _io is empty and nothing is left to advance.
    for (final r in _transfers.values.toList()) {
      if (r.inFlight == 0) _finish(r);
    }
  }
}

/// A request that is not a transfer, in flight on a pipelined worker.
base class _Op {
  final Call call;

  /// Whether it is a close, which answers once the connection fails as if
  /// it had closed the file: the server does, with the connection.
  final bool close;

  /// Whether the server answers it at once (a stat, a statvfs, an echo),
  /// so that it may time the round trip.
  final bool timed;

  /// Whether a request of it is on the way.
  bool get busy => true;

  const _Op(this.call, {required this.close, this.timed = false});
}

/// A whole-file read, or the read of a range longer than one request
/// carries: several requests, in flight as one call from the first to the
/// close of the file.
final class _LongRead extends _Op {
  /// The file.
  final String path;

  /// The range, or a null length for a whole file.
  final int offset;
  final int? length;

  /// Its place among the requests in flight.
  int key = 0;

  /// The buffer it holds, 0 for none, the bytes in it and those it is for.
  int address = 0;
  int got = 0;
  int want = 0;

  /// Which file the first request of a whole-file read found.
  FileIdentity? file;

  /// Whether every byte is there, and only the close is awaited.
  bool whole = false;

  /// Whether a request that is no sub-read is on the way.
  @override
  bool busy = true;

  _LongRead(super.call, this.path, {this.offset = 0, this.length})
    : super(close: false);
}

/// The length that reads a file as far as it goes.
const int _wholeFile = 0x7FFFFFFFFFFFFFFF;

/// A request that is not a transfer, waiting for room among those in flight.
final class _Turn {
  final Call call;

  /// Sends the request; false when it has to go sync instead.
  final bool Function() start;

  /// Whether it is a close (see [_Op.close]).
  final bool close;

  const _Turn(this.call, this.start, {required this.close});
}

/// One direction of a pipelined worker's transfers: the reads, or the
/// writes.
final class _Lane {
  /// The bytes to keep in flight, and the size of the parts.
  final LaneWindow window;

  /// The transfers with bytes still to send, oldest first.
  final Queue<_Transfer> toSend = Queue();

  /// Bytes of the parts in flight.
  int inFlight = 0;

  bool refilling = false;
  bool again = false;

  /// When the parts of a burst went out, the first with nothing in flight,
  /// while none of them is back, and their bytes so far.
  int? burstAt;
  int _burstBytes = 0;

  /// A part of [n] bytes is about to go out, on a line that has nothing
  /// else in flight when it is [alone]: the bytes of its burst up to it and
  /// when that began, which time the link ([LinkBoard.carried]); null when
  /// it is in none, or the window has its size already.
  (int, int)? burst(int n, LinkBoard? board, {required bool alone}) {
    if (board == null || !board.startup(write: window.write)) return null;
    if (inFlight == 0) {
      burstAt = alone ? board.now : null;
      _burstBytes = 0;
    }
    final at = burstAt;
    return at == null ? null : (_burstBytes += n, at);
  }

  /// The bytes of [r] and of what waits behind it.
  int moving(_Transfer r) =>
      toSend.fold(r.length, (n, o) => identical(o, r) ? n : n + o.length);

  _Lane(this.window);
}

/// The I/O of one handle of a pipelined worker: what is in flight on it,
/// and what waits to keep its order.
final class _HandleIo {
  /// The reads and writes in flight on the handle.
  final List<_Transfer> running = [];

  /// Whether a barrier runs: a flush or a truncation, a sync call.
  bool barrier = false;

  /// The calls held, in the order they came.
  final Queue<Call> waiting = Queue();

  /// Whether its [CloseHandle] has come: the I/O after it fails.
  bool closing = false;

  bool get idle => running.isEmpty && !barrier && waiting.isEmpty;

  /// Whether what is in flight holds [c]: a read or a write waits for a
  /// barrier and for the transfers of its range one of which writes, so the
  /// last sent wins; a barrier (a close, a flush, a truncation) for
  /// everything.
  bool holds(Call c) {
    if (barrier) return true;
    final (offset, length, write) = switch (c.request) {
      ReadHandle(:final offset, :final length) ||
      ReadHandleInto(:final offset, :final length) => (offset, length, false),
      WriteHandle(:final offset, :final length) => (offset, length, true),
      _ => (0, null, true),
    };
    if (length == null) return running.isNotEmpty;
    return running.any(
      (r) =>
          (write || r.write) &&
          offset < r.offset + r.length &&
          r.offset < offset + length,
    );
  }
}

/// One [ReadHandle], [ReadHandleInto] or [WriteHandle] of a pipelined
/// worker, into or from one buffer of [length] bytes.
final class _Transfer {
  final Call call;
  final int handleId;
  final Smb2Handle handle;
  final int offset;
  final int length;
  final Pointer<Uint8> buf;

  /// Whether [buf] is this read's, to free when it is not handed over; a
  /// [ReadHandleInto]'s or a write's buffer is the caller's.
  final bool owned;

  /// Whether it writes [buf] to the file.
  final bool write;

  /// What answers the call once the read is done, in place of the read's
  /// own answer: the rest of an [OpenRead] answers with the handle.
  final void Function(_Transfer r)? then;

  /// Whether it is part of a [_LongRead], which answers the call.
  final bool long;

  /// The first byte not sent yet.
  int next = 0;

  /// Where the file ends, as far as the replies tell: [length] until a
  /// sub-read comes back empty.
  int end;

  /// Ranges to ask again: the rest of short replies, or one the window had
  /// no room for.
  final List<(int, int)> retries = [];

  int inFlight = 0;
  Smb2Exception? error;
  bool aborted = false;
  bool answered = false;
  bool finished = false;

  _Transfer(
    this.call,
    this.handleId,
    this.handle,
    this.offset,
    this.length,
    this.buf, {
    required this.owned,
    this.write = false,
    this.then,
    this.long = false,
  }) : end = length;

  void free() {
    if (owned) malloc.free(buf);
  }

  /// Whether something of it is left to send.
  bool get sending =>
      error == null &&
      !aborted &&
      (next < end || retries.any((range) => range.$1 < end));

  /// The next range to send, of [size] bytes at most; null when none is
  /// left. A range to ask again is cut to [size] too: the sub-reads may
  /// have shrunk since it was first sent.
  (int, int)? take(int size) {
    if (error != null || aborted) return null;
    while (retries.isNotEmpty) {
      final (start, n) = retries.removeLast();
      if (start >= end) continue;
      final m = min(min(n, end - start), size);
      if (m < n) retries.add((start + m, n - m));
      return (start, m);
    }
    if (next >= end) return null;
    final start = next;
    final n = min(size, end - next);
    next += n;
    return (start, n);
  }
}
