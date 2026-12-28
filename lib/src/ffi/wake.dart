// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// A wake-up descriptor for the event loop of a pipelined worker: the
/// worker polls its socket and the read end, and the pool's isolate writes a
/// byte to the write end after each request it sends, so a worker waiting
/// on the network turns to its messages at once.
///
/// For a sync worker it is what interrupts its call: the pool's isolate
/// writes the id of a call it cancels as a token
/// ([WakeChannel.signalToken]), and the wait of libsmb2 the call is in
/// returns when it reads its own (smb2_set_interrupt_fd).
///
/// POSIX: a non-blocking pipe, through the process's own libc. Windows:
/// WSAPoll takes sockets only, so a pair of loopback UDP sockets, the
/// sender connected to the receiver, both non-blocking; TCP ones for
/// [WakeChannel.openWithOwner], where the receiver has to see the end of the
/// sender.
library;

import 'dart:ffi';
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';

import 'libc_family.dart';
import 'poll.dart';

/// The two ends of one wake-up channel. Both are made and closed by the
/// pool's isolate: the worker only polls and drains [readFd], and the
/// channel is closed once the worker's isolate has exited, so no
/// descriptor is closed while the other side may still use its number.
final class WakeChannel implements Finalizable {
  /// The end the worker polls and drains: a pipe's read end or the
  /// receiving socket.
  final int readFd;

  /// The end [signal] writes to.
  final int writeFd;

  bool _closed = false;

  WakeChannel._(this.readFd, this.writeFd);

  /// A new channel; throws a [StateError] when the system refuses one.
  factory WakeChannel.open() =>
      Platform.isWindows ? _openWindows() : _openPosix();

  /// A new channel, as [WakeChannel.open], that also ends the other side's
  /// wait once this isolate is gone, as when a program ends by an error
  /// nobody caught: the VM waits for every isolate, one in a long poll too.
  /// The other side then finds it [isAbandoned].
  factory WakeChannel.openWithOwner() {
    final channel = Platform.isWindows
        ? _openWindows(stream: true)
        : _openPosix();
    // Only the write end: the other side may still use the number of its own.
    _closeFd.attach(
      channel,
      Pointer.fromAddress(channel.writeFd),
      detach: channel,
    );
    return channel;
  }

  /// Closes the descriptor its token is the number of.
  static final NativeFinalizer _closeFd = NativeFinalizer(
    Platform.isWindows
        ? DynamicLibrary.open('ws2_32.dll').lookup('closesocket')
        : DynamicLibrary.process().lookup('close'),
  );

  /// Whether the isolate that made the channel of [readFd] with
  /// [WakeChannel.openWithOwner] is gone.
  static bool isAbandoned(int readFd) {
    final events = pollSocket(readFd, pollEvents, 0);
    return events > 0 && events & _closedEvents != 0;
  }

  /// POLLERR, POLLHUP and POLLNVAL.
  static int get _closedEvents => Platform.isWindows ? 0x0007 : 0x0038;

  /// Closes the read end of a channel that [isAbandoned].
  static void closeAbandoned(int readFd) {
    Platform.isWindows ? _ws.closesocket(readFd) : _posix.close(readFd);
  }

  /// Writes one byte, without blocking: a full channel already wakes the
  /// worker, so the byte is dropped then. Does nothing once [close]d.
  void signal() {
    if (_closed) return;
    final b = _byte;
    if (Platform.isWindows) {
      _ws.send(writeFd, b, 1, 0);
    } else {
      _posix.write(writeFd, b.cast(), 1);
    }
  }

  /// Writes [token] as 8 bytes in host byte order, in one piece (a pipe
  /// writes up to PIPE_BUF bytes at once; a datagram is whole), without
  /// blocking: on a full channel it is dropped, and the call it would have
  /// interrupted runs to its end. Does nothing once [close]d.
  void signalToken(int token) {
    if (_closed) return;
    final t = _token..value = token;
    if (Platform.isWindows) {
      _ws.send(writeFd, t.cast(), 8, 0);
    } else {
      _posix.write(writeFd, t.cast(), 8);
    }
  }

  /// Closes both ends. Closing it again does nothing.
  void close() {
    if (_closed) return;
    _closed = true;
    _closeFd.detach(this);
    if (Platform.isWindows) {
      _ws.closesocket(readFd);
      _ws.closesocket(writeFd);
      _ws.cleanup();
    } else {
      _posix.close(readFd);
      _posix.close(writeFd);
    }
  }

  /// The bits [readFd] is polled for: POLLIN, or POLLRDNORM for WSAPoll.
  static int get pollEvents => Platform.isWindows ? 0x0100 : 0x0001;

  /// Reads every token waiting on [readFd], written by [signalToken], in
  /// the order they came. Each is whole: a pipe writes 8 bytes in one
  /// piece, and a datagram is read whole.
  static List<int> readTokens(int readFd) {
    final buf = calloc<Int64>(_drainSize ~/ 8);
    try {
      final tokens = <int>[];
      while (true) {
        final n = Platform.isWindows
            ? _ws.recv(readFd, buf.cast(), _drainSize, 0)
            : _posix.read(readFd, buf.cast(), _drainSize);
        if (n <= 0) return tokens;
        for (var i = 0; i < n ~/ 8; i++) {
          tokens.add(buf[i]);
        }
      }
    } finally {
      calloc.free(buf);
    }
  }

  /// Reads every byte waiting on [readFd], so the next poll waits again.
  static void drain(int readFd) {
    final buf = calloc<Uint8>(_drainSize);
    try {
      if (Platform.isWindows) {
        while (_ws.recv(readFd, buf, _drainSize, 0) > 0) {}
      } else {
        while (_posix.read(readFd, buf.cast(), _drainSize) > 0) {}
      }
    } finally {
      calloc.free(buf);
    }
  }
}

/// One byte for [WakeChannel.signal], which the pool's isolate sends: made
/// once for it, never freed. The worker's [WakeChannel.drain] makes its
/// buffer for each drain instead, which a worker that ends does not keep.
final Pointer<Uint8> _byte = calloc<Uint8>();

/// The 8 bytes of [WakeChannel.signalToken], made once as [_byte] is.
final Pointer<Int64> _token = calloc<Int64>();
const int _drainSize = 256;

// ─── POSIX ─────────────────────────────────────────────────────────────────

final class _Posix {
  final int Function(Pointer<Int32>) pipe;
  final int Function(int, int, int) fcntl;
  final int Function(int, Pointer<Void>, int) write;
  final int Function(int, Pointer<Void>, int) read;
  final int Function(int) close;

  _Posix(DynamicLibrary libc)
    : pipe = libc
          .lookupFunction<
            Int Function(Pointer<Int32>),
            int Function(Pointer<Int32>)
          >('pipe', isLeaf: true),
      // fcntl is variadic: its third argument goes as one.
      fcntl = libc
          .lookupFunction<
            Int Function(Int, Int, VarArgs<(Int,)>),
            int Function(int, int, int)
          >('fcntl', isLeaf: true),
      write = libc
          .lookupFunction<
            IntPtr Function(Int, Pointer<Void>, Size),
            int Function(int, Pointer<Void>, int)
          >('write', isLeaf: true),
      read = libc
          .lookupFunction<
            IntPtr Function(Int, Pointer<Void>, Size),
            int Function(int, Pointer<Void>, int)
          >('read', isLeaf: true),
      close = libc.lookupFunction<Int Function(Int), int Function(int)>(
        'close',
        isLeaf: true,
      );
}

final _Posix _posix = _Posix(DynamicLibrary.process());

const int _fGetFl = 3;
const int _fSetFl = 4;
const int _fSetFd = 2;
const int _fdCloexec = 1;

/// O_NONBLOCK: 0x4 on Darwin, 0x800 with glibc, bionic and musl.
int get _oNonblock => libcFamily == LibcFamily.darwin ? 0x4 : 0x800;

WakeChannel _openPosix() {
  final fds = calloc<Int32>(2);
  try {
    if (_posix.pipe(fds) != 0) throw StateError('pipe() failed');
    final r = fds[0], w = fds[1];
    for (final fd in [r, w]) {
      final flags = _posix.fcntl(fd, _fGetFl, 0);
      if (flags < 0 ||
          _posix.fcntl(fd, _fSetFl, flags | _oNonblock) < 0 ||
          _posix.fcntl(fd, _fSetFd, _fdCloexec) < 0) {
        _posix.close(r);
        _posix.close(w);
        throw StateError('fcntl() failed on the wake-up pipe');
      }
    }
    return WakeChannel._(r, w);
  } finally {
    calloc.free(fds);
  }
}

// ─── Windows ───────────────────────────────────────────────────────────────

final class _Winsock {
  final int Function(int, Pointer<Void>) startup;
  final int Function() cleanup;
  final int Function(int, int, int) socket;
  final int Function(int, Pointer<Uint8>, int) bind;
  final int Function(int, Pointer<Uint8>, Pointer<Int32>) getsockname;
  final int Function(int, Pointer<Uint8>, int) connect;
  final int Function(int, int) listen;
  final int Function(int, Pointer<Uint8>, Pointer<Int32>) accept;
  final int Function(int, int, int, Pointer<Uint32>, int) setsockopt;
  final int Function(int, Pointer<Uint8>, int, int) send;
  final int Function(int, Pointer<Uint8>, int, int) recv;
  final int Function(int, int, Pointer<Uint32>) ioctlsocket;
  final int Function(int) closesocket;

  _Winsock(DynamicLibrary ws2)
    : startup = ws2
          .lookupFunction<
            Int32 Function(Uint16, Pointer<Void>),
            int Function(int, Pointer<Void>)
          >('WSAStartup'),
      cleanup = ws2.lookupFunction<Int32 Function(), int Function()>(
        'WSACleanup',
      ),
      socket = ws2
          .lookupFunction<
            IntPtr Function(Int32, Int32, Int32),
            int Function(int, int, int)
          >('socket', isLeaf: true),
      bind = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint8>, Int32),
            int Function(int, Pointer<Uint8>, int)
          >('bind', isLeaf: true),
      getsockname = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint8>, Pointer<Int32>),
            int Function(int, Pointer<Uint8>, Pointer<Int32>)
          >('getsockname', isLeaf: true),
      connect = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint8>, Int32),
            int Function(int, Pointer<Uint8>, int)
          >('connect'),
      listen = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Int32),
            int Function(int, int)
          >('listen', isLeaf: true),
      accept = ws2
          .lookupFunction<
            IntPtr Function(IntPtr, Pointer<Uint8>, Pointer<Int32>),
            int Function(int, Pointer<Uint8>, Pointer<Int32>)
          >('accept'),
      setsockopt = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Int32, Int32, Pointer<Uint32>, Int32),
            int Function(int, int, int, Pointer<Uint32>, int)
          >('setsockopt', isLeaf: true),
      send = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint8>, Int32, Int32),
            int Function(int, Pointer<Uint8>, int, int)
          >('send', isLeaf: true),
      recv = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint8>, Int32, Int32),
            int Function(int, Pointer<Uint8>, int, int)
          >('recv', isLeaf: true),
      ioctlsocket = ws2
          .lookupFunction<
            Int32 Function(IntPtr, Int32, Pointer<Uint32>),
            int Function(int, int, Pointer<Uint32>)
          >('ioctlsocket', isLeaf: true),
      closesocket = ws2
          .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
            'closesocket',
            isLeaf: true,
          );
}

final _Winsock _ws = _Winsock(DynamicLibrary.open('ws2_32.dll'));

const int _afInet = 2;
const int _sockDgram = 2;
const int _ipprotoUdp = 17;
const int _sockStream = 1;
const int _ipprotoTcp = 6;
const int _tcpNodelay = 1;

/// FIONBIO, as the signed 32-bit `long` ioctlsocket takes.
final int _fionbio = 0x8004667E.toSigned(32);

/// INVALID_SOCKET (~0) and SOCKET_ERROR (-1) as Dart sees them.
const int _invalidSocket = -1;

/// The pair, of TCP sockets with [stream].
WakeChannel _openWindows({bool stream = false}) {
  // WSADATA is 408 bytes on 64-bit Windows: 512 is room enough.
  final data = calloc<Uint8>(512);
  final addr = calloc<Uint8>(16);
  final len = calloc<Int32>();
  final on = calloc<Uint32>()..value = 1;
  var r = _invalidSocket, w = _invalidSocket, listener = _invalidSocket;
  var started = false, rethrowing = false;
  try {
    if (_ws.startup(0x0202, data.cast()) != 0) {
      throw StateError('WSAStartup failed');
    }
    started = true;
    final type = stream ? _sockStream : _sockDgram;
    final protocol = stream ? _ipprotoTcp : _ipprotoUdp;
    final bound = _ws.socket(_afInet, type, protocol);
    stream ? listener = bound : r = bound;
    w = _ws.socket(_afInet, type, protocol);
    if (bound == _invalidSocket || w == _invalidSocket) {
      throw StateError('socket() failed for the wake-up pair');
    }
    // sockaddr_in for 127.0.0.1, port 0: the system picks one.
    addr
      ..[0] = _afInet
      ..[1] = 0
      ..[2] = 0
      ..[3] = 0
      ..[4] = 127
      ..[5] = 0
      ..[6] = 0
      ..[7] = 1;
    len.value = 16;
    if (_ws.bind(bound, addr, 16) != 0 ||
        _ws.getsockname(bound, addr, len) != 0 ||
        (stream && _ws.listen(bound, 8) != 0) ||
        _ws.connect(w, addr, 16) != 0) {
      throw StateError('Cannot set up the wake-up socket pair');
    }
    if (stream) {
      len.value = 16;
      if (_ws.getsockname(w, addr, len) != 0) {
        throw StateError('Cannot set up the wake-up socket pair');
      }
      final port = (addr[2], addr[3]);
      // Another program may have connected first: it is let go.
      while (true) {
        len.value = 16;
        r = _ws.accept(listener, addr, len);
        if (r == _invalidSocket) {
          throw StateError('accept() failed for the wake-up pair');
        }
        if ((addr[2], addr[3]) == port) break;
        _ws.closesocket(r);
        r = _invalidSocket;
      }
      // Each signal goes at once, not with the next one.
      _ws.setsockopt(w, _ipprotoTcp, _tcpNodelay, on, 4);
    }
    if (_ws.ioctlsocket(r, _fionbio, on) != 0 ||
        _ws.ioctlsocket(w, _fionbio, on) != 0) {
      throw StateError('Cannot set up the wake-up socket pair');
    }
    return WakeChannel._(r, w);
  } catch (_) {
    if (r != _invalidSocket) _ws.closesocket(r);
    if (w != _invalidSocket) _ws.closesocket(w);
    rethrowing = true;
    rethrow;
  } finally {
    if (listener != _invalidSocket) _ws.closesocket(listener);
    if (rethrowing && started) _ws.cleanup();
    calloc
      ..free(data)
      ..free(addr)
      ..free(len)
      ..free(on);
  }
}
