// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The callback type of libsmb2's async calls, which the pipelined workers
/// pass as NativeCallables. The calls themselves are in libsmb2.g.dart.
library;

import 'dart:ffi';

import 'libsmb2.g.dart';

/// `smb2_command_cb`: the callback of an async call, with the context, the
/// status (a count or a negative errno for these calls), the command's data
/// and the caller's pointer.
typedef Smb2CommandCb =
    Void Function(Pointer<smb2_context>, Int, Pointer<Void>, Pointer<Void>);
