// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The faults a worker simulates for the tests: the state the [Injection]
/// requests set, and the points of the serving path that consult it.
part of 'worker_main.dart';

/// The faults [server] simulates, each armed by its [Injection] request
/// and spent by the call it hits. Consulted where a call is taken
/// ([intercept]), where a handle read or the read of an open starts
/// ([emptyRead], [readLength]),
/// where a server-side copy is sent ([checkCopy]) and where a pipelined
/// sub-read goes out ([subReadLength]); nothing is armed outside the
/// tests.
final class _Faults {
  final _Server server;

  /// The next requests that fail with a connection error.
  int _failNext = 0;
  bool _hangNext = false;
  bool _emptyReadNext = false;
  bool _shortReadNext = false;
  bool _refuseCopy = false;
  bool _loseReply = false;

  /// The next sub-reads of a pipelined worker that ask for half their
  /// bytes.
  int _shortSubReads = 0;

  _Faults(this.server);

  /// Answers [r], an [Injection].
  Object? serve(Injection r) {
    switch (r) {
      case InjectFailures(:final count):
        _failNext = count;
      case InjectHang():
        _hangNext = true;
      case InjectEmptyRead():
        _emptyReadNext = true;
      case InjectShortRead():
        _shortReadNext = true;
      case InjectRefuseCopy():
        _refuseCopy = true;
      case InjectShortSubReads(:final count):
        // Only a pipelined worker splits its reads.
        if (server.async != null) _shortSubReads = count;
      case InjectHandleCount():
        return server.handles.length;
      case InjectFileCompounds():
        return debugFileCompounds;
      case InjectInFlight():
        return server.async?.pipeline.pending ?? 0;
      case InjectWindow():
        final room = server.async?.reads.window.room;
        return room == null ? null : (window: room.window, subRead: room.part);
      case InjectLoseReply():
        _loseReply = true;
      case InjectBusy(:final milliseconds):
        sleep(Duration(milliseconds: milliseconds));
      case InjectSkipped():
        return server.skipped;
      case InjectExit():
        Isolate.exit();
      default:
        throw StateError('Unknown injection ${r.runtimeType}');
    }
    return null;
  }

  /// Whether [c] is taken by a hang or a failure, which it then answers
  /// (or not). The injections and the aborts are never taken.
  bool intercept(Call c) {
    final r = c.request;
    if (r is Injection || r is AbortCall) return false;
    if (_hangNext) {
      _hangNext = false;
      return true;
    }
    if (_failNext > 0) {
      _failNext--;
      server._fail(
        c,
        const Smb2Exception(
          'Injected connection failure',
          type: Smb2ErrorType.connection,
        ),
      );
      return true;
    }
    return false;
  }

  /// Whether the handle read starting now returns no bytes.
  bool emptyRead() {
    if (!_emptyReadNext) return false;
    _emptyReadNext = false;
    return true;
  }

  /// Whether the reply of [r], done already, is lost to a connection
  /// failure instead of sent.
  bool loseReply(Request<Object?> r) {
    if (!_loseReply ||
        r is! Rename &&
            r is! DeleteFile &&
            r is! Mkdir &&
            r is! Rmdir &&
            r is! CreateFile &&
            r is! Batch) {
      return false;
    }
    _loseReply = false;
    return true;
  }

  /// The bytes the handle read starting now asks for, of [length]; or
  /// those an open hands back, of the [length] it read.
  int readLength(int length) {
    if (!_shortReadNext || length <= 1) return length;
    _shortReadNext = false;
    return length - 1;
  }

  /// Whether the copies of [batch] are refused.
  bool refuses(Batch batch) => _refuseCopy && batch.kind == BatchKind.copy;

  /// The errno of that refusal: that of a server without the request, in the
  /// numbering of the platform.
  static final int refusal = Iterable<int>.generate(200).firstWhere(
    (errno) => Smb2ErrorType.fromErrno(errno) == Smb2ErrorType.notSupported,
  );

  /// Throws when the server-side copies are refused.
  void checkCopy() {
    if (_refuseCopy) {
      throw const Smb2Exception(
        'Injected refusal of the server-side copy',
        type: Smb2ErrorType.notSupported,
        ntStatus: 0xC00000BB,
      );
    }
  }

  /// The bytes a pipelined sub-read of [n] asks libsmb2 for.
  int subReadLength(int n) {
    if (_shortSubReads <= 0 || n <= 1) return n;
    _shortSubReads--;
    return n ~/ 2;
  }
}
