// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// smb2_get_fd() and smb2_set_interrupt_fd() with libsmb2's `t_socket` at
/// its real width.
///
/// `t_socket` is an `int` everywhere but on Windows, where it is a Winsock
/// `SOCKET`, as wide as a pointer. The generated bindings, made from the
/// headers as a Linux build sees them, pass an `int`: on 64-bit Windows
/// that carries the lower half of the descriptor only, and the upper half
/// of a -1 (INVALID_SOCKET, which removes the descriptor) is left to
/// chance. On Windows the same two symbols are bound again with
/// [IntPtr], which is as wide as `SOCKET` on both 32- and 64-bit Windows.
/// The rest of the package already passes descriptors as [IntPtr] there
/// (poll.dart, wake.dart).
@DefaultAsset('package:dart_smb2/libsmb2')
library;

import 'dart:ffi';
import 'dart:io' show Platform;

import 'libsmb2.g.dart';

final bool _windows = Platform.isWindows;

/// The descriptor libsmb2 polls, as smb2_get_fd() returns it; -1 when
/// there is none.
int smb2GetFd(Pointer<smb2_context> smb2) =>
    _windows ? _getFdWindows(smb2) : smb2_get_fd(smb2);

/// smb2_set_interrupt_fd(): [fd] -1 and [token] 0 remove the descriptor.
int smb2SetInterruptFd(Pointer<smb2_context> smb2, int fd, int token) =>
    _windows
    ? _setInterruptFdWindows(smb2, fd, token)
    : smb2_set_interrupt_fd(smb2, fd, token);

@Native<IntPtr Function(Pointer<smb2_context>)>(
  symbol: 'smb2_get_fd',
  isLeaf: true,
)
external int _getFdWindows(Pointer<smb2_context> smb2);

@Native<Int Function(Pointer<smb2_context>, IntPtr, Uint64)>(
  symbol: 'smb2_set_interrupt_fd',
  isLeaf: true,
)
external int _setInterruptFdWindows(
  Pointer<smb2_context> smb2,
  int fd,
  int token,
);
