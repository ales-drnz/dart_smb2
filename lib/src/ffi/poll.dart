// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// `poll()` on a socket, alone or with a wake-up channel, for the event
/// loops that serve change notifications and pipelined workers (libsmb2's
/// sync API has its own loop, which only waits for the reply of the call in
/// progress).
///
/// POSIX `poll` from the process (Linux, Android, macOS, iOS) and `WSAPoll`
/// from ws2_32 on Windows. The event bits are passed through untouched:
/// they come from `smb2_which_events` and go back to `smb2_service`, both
/// compiled against the same platform headers.
library;

import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';

final class _PollFd extends Struct {
  @Int32()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

final class _WsaPollFd extends Struct {
  @IntPtr()
  external int fd;
  @Int16()
  external int events;
  @Int16()
  external int revents;
}

/// `nfds_t`: unsigned long on glibc, unsigned int on bionic and Darwin.
@AbiSpecificIntegerMapping({
  Abi.androidArm: Uint32(),
  Abi.androidArm64: Uint32(),
  Abi.androidIA32: Uint32(),
  Abi.androidX64: Uint32(),
  Abi.androidRiscv64: Uint32(),
  Abi.iosArm: Uint32(),
  Abi.iosArm64: Uint32(),
  Abi.iosX64: Uint32(),
  Abi.macosArm64: Uint32(),
  Abi.macosX64: Uint32(),
  Abi.linuxArm: Uint32(),
  Abi.linuxIA32: Uint32(),
  Abi.linuxRiscv32: Uint32(),
  Abi.linuxArm64: Uint64(),
  Abi.linuxX64: Uint64(),
  Abi.linuxRiscv64: Uint64(),
})
final class _NfdsT extends AbiSpecificInteger {
  const _NfdsT();
}

typedef _PosixPollC = Int Function(Pointer<_PollFd>, _NfdsT, Int);
typedef _PosixPoll = int Function(Pointer<_PollFd>, int, int);
typedef _WsaPollC = Int Function(Pointer<_WsaPollFd>, Uint32, Int);
typedef _WsaPoll = int Function(Pointer<_WsaPollFd>, int, int);

final _PosixPoll? _posixPoll = Platform.isWindows
    ? null
    : DynamicLibrary.process().lookupFunction<_PosixPollC, _PosixPoll>('poll');

final _WsaPoll? _wsaPoll = Platform.isWindows
    ? DynamicLibrary.open(
        'ws2_32.dll',
      ).lookupFunction<_WsaPollC, _WsaPoll>('WSAPoll')
    : null;

/// Where the C library keeps this thread's `errno`: `__errno_location` on
/// glibc and musl, `__errno` on bionic, `__error` on Darwin. Null on
/// Windows, whose `WSAPoll` is not interrupted by signals.
final Pointer<Int> Function()? _errnoLocation = () {
  if (Platform.isWindows) return null;
  final process = DynamicLibrary.process();
  for (final name in ['__errno_location', '__errno', '__error']) {
    if (process.providesSymbol(name)) {
      return process
          .lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
            name,
          );
    }
  }
  return null;
}();

/// `EINTR`, 4 in every C library dart_smb2 runs on.
const _eintr = 4;

/// Whether the poll that just failed was cut short by a signal. The Dart
/// VM's sampling profiler (on in a debug Flutter app with DevTools, or
/// `dart --profiler`) sends one to every thread about once a millisecond,
/// and `poll` is never restarted: such a poll found nothing, and is no
/// failure.
bool _interrupted() {
  final location = _errnoLocation;
  return location != null && location().value == _eintr;
}

/// Waits up to [timeoutMs] milliseconds (-1: no limit) for [events] on the
/// socket [fd], and returns the events that happened: 0 when the time ran
/// out or a signal cut the wait short (the caller polls again), -1 when
/// poll failed.
int pollSocket(int fd, int events, int timeoutMs) {
  if (_wsaPoll case final wsaPoll?) {
    final pfd = calloc<_WsaPollFd>();
    try {
      pfd.ref
        ..fd = fd
        ..events = events;
      final rc = wsaPoll(pfd, 1, timeoutMs);
      return rc < 0 ? -1 : (rc == 0 ? 0 : pfd.ref.revents & 0xFFFF);
    } finally {
      calloc.free(pfd);
    }
  }
  final pfd = calloc<_PollFd>();
  try {
    pfd.ref
      ..fd = fd
      ..events = events;
    final rc = _posixPoll!(pfd, 1, timeoutMs);
    if (rc < 0) return _interrupted() ? 0 : -1;
    return rc == 0 ? 0 : pfd.ref.revents & 0xFFFF;
  } finally {
    calloc.free(pfd);
  }
}

/// Waits up to [timeoutMs] milliseconds for [events] on the socket [fd] or
/// for [wakeEvents] on [wakeFd], and returns the socket's events (0 when
/// none, or when poll failed) and whether [wakeFd] is readable. A negative
/// [fd], a context with no socket, is left out: only [wakeFd] is waited for
/// then. `failed` is true when poll itself failed; a wait a signal cut
/// short is no failure, only a poll that found nothing.
({int revents, bool woke, bool failed}) pollSocketAndWake(
  int fd,
  int events,
  int wakeFd,
  int wakeEvents,
  int timeoutMs,
) {
  final withSocket = fd >= 0;
  // The two entries, the wake-up descriptor's and the socket's, are made
  // for each poll: a top-level buffer would outlive every worker isolate.
  if (_wsaPoll case final wsaPoll?) {
    final p = calloc<_WsaPollFd>(2);
    try {
      return _wsaPollPair(
        wsaPoll,
        p,
        fd,
        events,
        wakeFd,
        wakeEvents,
        withSocket,
        timeoutMs,
      );
    } finally {
      calloc.free(p);
    }
  }
  final p = calloc<_PollFd>(2);
  try {
    return _posixPollPair(
      p,
      fd,
      events,
      wakeFd,
      wakeEvents,
      withSocket,
      timeoutMs,
    );
  } finally {
    calloc.free(p);
  }
}

({int revents, bool woke, bool failed}) _wsaPollPair(
  _WsaPoll wsaPoll,
  Pointer<_WsaPollFd> p,
  int fd,
  int events,
  int wakeFd,
  int wakeEvents,
  bool withSocket,
  int timeoutMs,
) {
  p[0]
    ..fd = wakeFd
    ..events = wakeEvents
    ..revents = 0;
  p[1]
    ..fd = fd
    ..events = events
    ..revents = 0;
  final rc = wsaPoll(p, withSocket ? 2 : 1, timeoutMs);
  if (rc <= 0) return (revents: 0, woke: false, failed: rc < 0);
  return (
    revents: withSocket ? p[1].revents & 0xFFFF : 0,
    woke: p[0].revents != 0,
    failed: false,
  );
}

({int revents, bool woke, bool failed}) _posixPollPair(
  Pointer<_PollFd> p,
  int fd,
  int events,
  int wakeFd,
  int wakeEvents,
  bool withSocket,
  int timeoutMs,
) {
  p[0]
    ..fd = wakeFd
    ..events = wakeEvents
    ..revents = 0;
  p[1]
    ..fd = fd
    ..events = events
    ..revents = 0;
  final rc = _posixPoll!(p, withSocket ? 2 : 1, timeoutMs);
  if (rc <= 0) {
    return (revents: 0, woke: false, failed: rc < 0 && !_interrupted());
  }
  return (
    revents: withSocket ? p[1].revents & 0xFFFF : 0,
    woke: p[0].revents != 0,
    failed: false,
  );
}
