// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The async calls of libsmb2 that the pipelined workers use, bound by hand.
///
/// Every release binary exports them (libsmb2-scripts' verify/exports.txt
/// lists them, from upstream's lib/libsmb2.syms), but verify/symbols.txt,
/// the list each binary is checked to export and that tool/ffigen.dart
/// binds, does not name them yet. Until it does they live here, out of the
/// generated file that tool/bindings_drift.dart holds to that list. The
/// signatures are those of include/smb2/libsmb2.h.
// The C names, as in the generated bindings.
// ignore_for_file: non_constant_identifier_names
@DefaultAsset('package:dart_smb2/libsmb2')
library;

import 'dart:ffi';

import 'libsmb2.g.dart';

/// `smb2_command_cb`: the callback of an async call, with the context, the
/// status (a count or a negative errno for these calls), the command's data
/// and the caller's pointer.
typedef Smb2CommandCb =
    Void Function(Pointer<smb2_context>, Int, Pointer<Void>, Pointer<Void>);

/// Queues a read of up to [count] bytes of [fh] at [offset] into [buf].
/// libsmb2 may ask the server for fewer (MaxReadSize, the credits it has):
/// the callback gets the bytes read, 0 at the end of the file.
@Native<
  Int Function(
    Pointer<smb2_context>,
    Pointer<smb2fh>,
    Pointer<Uint8>,
    Uint32,
    Uint64,
    Pointer<NativeFunction<Smb2CommandCb>>,
    Pointer<Void>,
  )
>()
external int smb2_pread_async(
  Pointer<smb2_context> smb2,
  Pointer<smb2fh> fh,
  Pointer<Uint8> buf,
  int count,
  int offset,
  Pointer<NativeFunction<Smb2CommandCb>> cb,
  Pointer<Void> cbData,
);

/// Queues the compound stat of [path] into [st], which must live until the
/// callback.
@Native<
  Int Function(
    Pointer<smb2_context>,
    Pointer<Char>,
    Pointer<smb2_stat_64>,
    Pointer<NativeFunction<Smb2CommandCb>>,
    Pointer<Void>,
  )
>()
external int smb2_stat_async(
  Pointer<smb2_context> smb2,
  Pointer<Char> path,
  Pointer<smb2_stat_64> st,
  Pointer<NativeFunction<Smb2CommandCb>> cb,
  Pointer<Void> cbData,
);

/// Queues the space statistics of [path] into [statvfs], which must live
/// until the callback.
@Native<
  Int Function(
    Pointer<smb2_context>,
    Pointer<Char>,
    Pointer<Smb2StatVfsNative>,
    Pointer<NativeFunction<Smb2CommandCb>>,
    Pointer<Void>,
  )
>()
external int smb2_statvfs_async(
  Pointer<smb2_context> smb2,
  Pointer<Char> path,
  Pointer<Smb2StatVfsNative> statvfs,
  Pointer<NativeFunction<Smb2CommandCb>> cb,
  Pointer<Void> cbData,
);

/// Queues an echo.
@Native<
  Int Function(
    Pointer<smb2_context>,
    Pointer<NativeFunction<Smb2CommandCb>>,
    Pointer<Void>,
  )
>()
external int smb2_echo_async(
  Pointer<smb2_context> smb2,
  Pointer<NativeFunction<Smb2CommandCb>> cb,
  Pointer<Void> cbData,
);

/// Closes the socket of [smb2] and forgets its session, without calling
/// back the requests still queued on it: what a context with Dart callbacks
/// can still be given when its isolate is gone.
@Native<Void Function(Pointer<smb2_context>)>()
external void smb2_close_context(Pointer<smb2_context> smb2);
