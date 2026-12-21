// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The async side of a pipelined worker: reads split into sub-reads kept
/// in flight within a window, stats, statvfs and echoes sent at once, and
/// the event loop that completes them between the worker's messages.
part of 'worker_main.dart';

/// Serves a pipelined worker's [ReadHandle]s, [Stat]s, [StatVfs]s and
/// [Echo]es with libsmb2's async calls, so a stat does not wait for a whole
/// chunk of a stream; every other request stays sync, and its wait serves
/// the async ones too.
///
/// A read is split into sub-reads of [ReadWindow.subRead] bytes at most
/// (the server's MaxReadSize caps it), which go out in the order the reads
/// came, with no more than [ReadWindow.window] bytes in flight on the
/// connection: the replies a stat's waits behind. Both follow the link as
/// [window] measures it, from the sub-reads and the small requests that
/// come back. libsmb2 may answer a sub-read short, sizing it to
/// the credits it holds; the rest is asked again, and a sub-read that comes
/// back empty marks the end of the file. The read answers with the bytes
/// up to it, in one buffer, as a sync read would.
///
/// A handle closes only once its reads are back ([CloseHandle] waits), as
/// a reply writes to the handle; [AbortRead] stops the sub-reads of a read
/// whose caller gave up.
///
/// The event loop runs while something is in flight: it polls the socket
/// and the wake-up channel, which the main isolate signals after each
/// request, lets libsmb2 serve the socket, and goes back to the isolate's
/// messages when signalled, or every 50 ms.
final class _Async {
  final _Server server;
  final Smb2Pipeline pipeline;
  final int wakeFd;
  final ReadWindow window;

  /// Reads with bytes still to send, oldest first.
  final Queue<_Read> _toSend = Queue();

  /// Reads not finished yet, by call id.
  final Map<int, _Read> _reads = {};

  /// The stats, statvfs and echoes not answered yet.
  final Set<Call> _small = {};

  /// Reads not finished yet, by handle id.
  final Map<int, int> _readsOf = {};

  /// [CloseHandle]s waiting for the reads of their handle, by handle id.
  final Map<int, List<Call>> _closes = {};

  /// [CloseHandle]s whose reads are back, to run outside the callbacks.
  final List<Call> _readyCloses = [];

  /// Bytes of sub-reads in flight.
  int _inFlight = 0;

  /// Whether an echo that measures the round trip is in flight.
  bool _seeding = false;
  bool _scheduled = false;
  bool _refilling = false;
  bool _again = false;

  /// The failure of the connection, once the event loop has seen it: the
  /// requests in flight have failed with it, and new async ones do.
  Smb2Exception? _broken;

  _Async(this.server, this.pipeline, this.wakeFd, this.window);

  /// Takes [c] when it is served async, and returns whether it did; the
  /// others are served sync. Throws like a sync call when [c] fails before
  /// anything is queued.
  bool serve(Call c) {
    // A posted request (id 0) wants no answer: only a close is posted that
    // may meet reads in flight (an abandoned open's), and the abort.
    switch (c.request) {
      case ReadHandle(:final id, :final offset, :final length)
          when c.id != 0 && offset >= 0 && length > 0:
        _startRead(c, id, offset, length);
        return true;
      case ReadHandleInto(:final id, :final offset, :final length)
          when c.id != 0 && offset >= 0 && length > 0 && c.buffer != null:
        _startRead(c, id, offset, length, into: c.buffer);
        return true;
      case Stat(:final path) when c.id != 0:
        _send(c, (done) => pipeline.stat(path, done));
        return true;
      case StatVfs(:final path) when c.id != 0:
        _send(c, (done) => pipeline.statvfs(path, done));
        return true;
      case Echo() when c.id != 0:
        _send(c, (done) => pipeline.echo((e) => done(null, e)));
        return true;
      case CloseHandle(:final id) when (_readsOf[id] ?? 0) > 0:
        if (_broken != null) {
          // Its reads end only when the worker disconnects, which closes
          // the handle after them: see [_break].
          server.handles.remove(id);
          server._reply(c, null);
        } else {
          (_closes[id] ??= []).add(c);
        }
        return true;
      case AbortRead(:final id):
        final r = _reads[id];
        if (r != null) {
          r.aborted = true;
          _finish(r);
        }
        return true;
      default:
        return false;
    }
  }

  /// After a message or a sync call: closes the handles whose reads are
  /// back, and runs the event loop while something is in flight.
  void settle() {
    _runCloses();
    _kick();
  }

  /// Serves the connection until nothing is in flight, or it fails: before
  /// the worker closes its handles and logs off.
  void drain() {
    while (pipeline.pending > 0 && _broken == null) {
      try {
        if (pipeline.service(wakeFd, WakeChannel.pollEvents, 1000)) {
          WakeChannel.drain(wakeFd);
        }
      } on Smb2Exception catch (e) {
        _break(e);
      }
      _runCloses();
    }
    _runCloses();
  }

  /// Reads into a buffer of its own, or into the caller's at [into] (a
  /// [ReadHandleInto]), which it neither frees nor answers with.
  void _startRead(Call c, int id, int offset, int length, {int? into}) {
    final h = server._handle(id, 'Read');
    if (_broken case final e?) throw e;
    if (server.faults.emptyRead()) {
      server._reply(c, into == null ? const NativeBytes(0, 0) : 0);
      return;
    }
    final n = server.faults.readLength(length);
    final buf = into != null
        ? Pointer<Uint8>.fromAddress(into)
        : allocateBytes(n, 'the read', h.path);
    final r = _Read(c, id, h, offset, n, buf, owned: into == null);
    _reads[c.id] = r;
    _readsOf[id] = (_readsOf[id] ?? 0) + 1;
    _toSend.add(r);
    window.reading();
    if (window.wantsRtt && !_seeding && _inFlight == 0) _seedRtt();
    _refill();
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
    final at = window.now;
    _seeding = true;
    try {
      pipeline.echo((e) {
        _seeding = false;
        if (e != null) return;
        window.latency(at);
        if (again > 0 && _inFlight == 0 && _broken == null) {
          _seedRtt(again: again - 1);
        }
      });
    } on Smb2Exception {
      // The requests that follow meet the failure, if it lasts.
      _seeding = false;
    }
  }

  /// Sends sub-reads, oldest read first, while the window has room; always
  /// one when nothing is in flight. Runs again when a callback asks for it
  /// while it runs (a sub-read may complete before its call returns).
  void _refill() {
    if (_refilling) {
      _again = true;
      return;
    }
    _refilling = true;
    try {
      do {
        _again = false;
        var full = false;
        while (_toSend.isNotEmpty) {
          final r = _toSend.first;
          final range = r.take(window.subRead);
          if (range == null) {
            _toSend.removeFirst();
            continue;
          }
          final (start, n) = range;
          if (_inFlight > 0 && _inFlight + n > window.window) {
            r.retries.add(range);
            full = true;
            break;
          }
          _sendRead(r, start, n);
        }
        window.passEnded(full: full);
      } while (_again);
    } finally {
      _refilling = false;
    }
  }

  void _sendRead(_Read r, int start, int n) {
    final sample = window.sent(n, alone: pipeline.pending == 0);
    r.inFlight++;
    _inFlight += n;
    try {
      pipeline.read(
        r.handle,
        r.buf + start,
        server.faults.subReadLength(n),
        r.offset + start,
        (got, e) => _landed(r, start, n, sample, got, e),
      );
    } on Smb2Exception catch (e) {
      _landed(r, start, n, sample, 0, e);
    }
  }

  /// The reply to the sub-read of [n] bytes at [start] of [r], sent as
  /// [sample]: [got] bytes, or [e].
  void _landed(
    _Read r,
    int start,
    int n,
    ReadSample sample,
    int got,
    Smb2Exception? e,
  ) {
    r.inFlight--;
    _inFlight -= n;
    window.landed(sample, e == null ? got : 0);
    if (e != null) {
      r.error ??= e;
    } else if (got == 0) {
      if (start < r.end) r.end = start;
    } else if (got < n) {
      r.retries.add((start + got, n - got));
      // A later sub-read may have come back first, past the end, and taken
      // the read off the queue: put it back for the rest.
      if (r.sending && !_toSend.contains(r)) _toSend.add(r);
    }
    _finish(r);
    _refill();
  }

  /// Answers [r] once nothing of it is in flight or left to send, and frees
  /// its buffer unless the answer carries it.
  void _finish(_Read r) {
    if (r.finished || r.inFlight > 0 || r.sending) return;
    r.finished = true;
    _reads.remove(r.call.id);
    final left = (_readsOf[r.handleId] ?? 1) - 1;
    if (left > 0) {
      _readsOf[r.handleId] = left;
    } else {
      _readsOf.remove(r.handleId);
      final closes = _closes.remove(r.handleId);
      if (closes != null) _readyCloses.addAll(closes);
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
          'The read was abandoned',
          type: Smb2ErrorType.cancelled,
          path: r.handle.path,
        ),
      );
    } else if (!r.owned) {
      server._reply(r.call, r.end);
    } else if (r.end == 0) {
      r.free();
      server._reply(r.call, const NativeBytes(0, 0));
    } else {
      server._reply(r.call, NativeBytes(r.buf.address, r.end));
    }
  }

  /// Queues [c] with [queue], answering it from the callback.
  void _send(
    Call c,
    void Function(void Function(Object?, Smb2Exception?) done) queue,
  ) {
    if (_broken case final e?) throw e;
    _small.add(c);
    // Its time is the round trip only when no sub-read is ahead of it.
    final at = _inFlight == 0 ? window.now : null;
    try {
      queue((value, e) {
        if (!_small.remove(c)) return;
        if (at != null && e == null) window.latency(at);
        e == null ? server._reply(c, value) : server._fail(c, e);
      });
    } catch (_) {
      _small.remove(c);
      rethrow;
    }
  }

  void _runCloses() {
    while (_readyCloses.isNotEmpty) {
      final c = _readyCloses.removeAt(0);
      try {
        server._run(c.request, null);
        server._reply(c, null);
      } on Smb2Exception catch (e) {
        server._fail(c, e);
      } catch (e) {
        server._fail(c, Smb2Exception('Unexpected worker error: $e', cause: e));
      }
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
      _runCloses();
      if (woke || clock.elapsedMilliseconds >= 50) break;
    }
    _kick();
  }

  /// The connection failed under the event loop, which closed its socket:
  /// everything in flight fails with [e]. libsmb2 still holds the
  /// sub-reads' buffers, which no byte reaches any more; their callbacks
  /// free the worker's own, with a shutdown at the latest when the worker
  /// disconnects. A close waiting for them answers at once: the handle
  /// stays the client's, which closes it when it disconnects.
  void _break(Smb2Exception e) {
    _broken = e;
    _toSend.clear();
    for (final r in _reads.values) {
      r.error ??= e;
      if (!r.answered) {
        r.answered = true;
        server._fail(r.call, e);
      }
    }
    for (final c in _small.toList()) {
      server._fail(c, e);
    }
    _small.clear();
    for (final MapEntry(key: id, value: calls) in _closes.entries) {
      server.handles.remove(id);
      for (final c in calls) {
        server._reply(c, null);
      }
    }
    _closes.clear();
  }
}

/// One [ReadHandle] or [ReadHandleInto] of a pipelined worker, into one
/// buffer of [length] bytes.
final class _Read {
  final Call call;
  final int handleId;
  final Smb2Handle handle;
  final int offset;
  final int length;
  final Pointer<Uint8> buf;

  /// Whether [buf] is this read's, to free when it is not handed over; a
  /// [ReadHandleInto]'s buffer is the caller's.
  final bool owned;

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

  _Read(
    this.call,
    this.handleId,
    this.handle,
    this.offset,
    this.length,
    this.buf, {
    required this.owned,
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
